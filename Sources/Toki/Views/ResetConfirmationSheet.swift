import SwiftUI

func resetGrantPresentationItems(
    provider: Provider,
    grants: [ResetGrantItem]
) -> [ResetGrantItem] {
    guard provider == .codex else { return grants }

    return grants.flatMap { grant in
        guard grant.count > 1 else { return [grant] }

        return (0..<grant.count).map { index in
            var item = grant
            item.id = index == 0 ? grant.id : "\(grant.id)-display-\(index)"
            item.count = 1
            item.isNext = index == 0 && grant.isNext
            if index > 0 {
                item.expiry = nil
                item.redemptionID = nil
            }
            return item
        }
    }
}

func resetGrantExpiryText(for expiry: Date?, provider: Provider) -> String {
    guard let expiry else { return provider == .codex ? "Not provided" : "—" }
    return resetDescription(for: expiry)
}

struct ResetConfirmationSheet: View {
    var snapshot: AccountSnapshot
    var accountDisplayName: String? = nil
    var selectedGroup: ResetCreditGroup? = nil
    var onConfirm: (_ targetGrantID: String?) -> Void
    var onCancel: () -> Void

    @Environment(\.dismiss) private var dismiss

    private var presentationGrants: [ResetGrantItem] {
        resetGrantPresentationItems(provider: snapshot.provider, grants: snapshot.allResetGrants)
    }

    private var activeGrant: ResetGrantItem? {
        if let selectedGroup {
            let targetID = selectedGroup.grantID ?? selectedGroup.id
            if let match = presentationGrants.first(where: { $0.id == targetID || $0.redemptionID == targetID }) {
                return match
            }
        }
        return presentationGrants.first(where: { $0.isNext }) ?? presentationGrants.first
    }

    private var upcomingGrants: [ResetGrantItem] {
        guard let active = activeGrant else { return [] }
        var list: [ResetGrantItem] = []
        if snapshot.provider != .codex, active.count > 1 {
            var remaining = active
            remaining.count = active.count - 1
            remaining.isNext = false
            list.append(remaining)
        }
        for item in presentationGrants where item.id != active.id {
            var queued = item
            queued.isNext = false
            list.append(queued)
        }
        return list
    }

    private var targetGrantID: String? {
        if snapshot.provider == .codex {
            return activeGrant?.redemptionID
        }
        if let grantID = selectedGroup?.grantID {
            return grantID
        }
        if let active = activeGrant, active.id != "codex-reset" {
            return active.id
        }
        return snapshot.resetCreditGroups.first(where: { $0.canRedeemNow })?.grantID
    }

    private struct QuotaWarning {
        var isExhausted: Bool
        var message: String
    }

    private var quotaWarning: QuotaWarning {
        let isFable = selectedGroup?.kind == .fable || activeGrant?.kind == .fable

        if isFable {
            let fableWindow = snapshot.modelWindows.first { $0.label.lowercased().contains("fable") }
            if let fableWindow {
                if fableWindow.percentLeft <= 0 {
                    return QuotaWarning(
                        isExhausted: true,
                        message: "Your Fable quota is currently exhausted. Redeeming a Fable reset will restore your quota immediately."
                    )
                }
                return QuotaWarning(
                    isExhausted: false,
                    message: "You still have \(fableWindow.percentLeft)% of this Fable window left. Redeeming a Fable reset now will discard that remaining quota."
                )
            }
            return QuotaWarning(
                isExhausted: false,
                message: "Redeeming a Fable reset now will discard any quota remaining in your 7-day Fable window."
            )
        }

        let clears = activeGrant?.clears ?? []
        let clears5h = clears.isEmpty || clears.contains(where: { $0.lowercased().contains("five_hour") })
        let clears7d = clears.isEmpty || clears.contains(where: {
            $0.lowercased() == "seven_day" || ($0.lowercased().contains("seven_day") && !$0.lowercased().contains("fable"))
        })

        let fiveHour = clears5h ? snapshot.planWindows.first(where: { $0.label.contains("5h") || $0.label.contains("Daily") }) : nil
        let sevenDay = clears7d ? snapshot.planWindows.first(where: { $0.label.contains("7d") || $0.label.contains("Weekly") }) : nil

        if let fiveHour, let sevenDay {
            if fiveHour.percentLeft <= 0 && sevenDay.percentLeft <= 0 {
                return QuotaWarning(
                    isExhausted: true,
                    message: "Your rate limit quota is currently exhausted. Redeeming a reset will restore your quota immediately."
                )
            }
            var parts: [String] = []
            if fiveHour.percentLeft > 0 {
                parts.append("\(fiveHour.percentLeft)% of 5h window")
            }
            if sevenDay.percentLeft > 0 {
                parts.append("\(sevenDay.percentLeft)% of weekly window")
            }
            let remainingText = parts.isEmpty ? "quota" : parts.joined(separator: " and ")
            return QuotaWarning(
                isExhausted: false,
                message: "You still have \(remainingText) left. Redeeming a reset now will discard that remaining quota."
            )
        } else if let sevenDay {
            if sevenDay.percentLeft <= 0 {
                return QuotaWarning(
                    isExhausted: true,
                    message: "Your weekly rate limit quota is currently exhausted. Redeeming a reset will restore your quota immediately."
                )
            }
            return QuotaWarning(
                isExhausted: false,
                message: "You still have \(sevenDay.percentLeft)% of your weekly window left. Redeeming a reset now will discard that remaining quota."
            )
        } else if let fiveHour {
            if fiveHour.percentLeft <= 0 {
                return QuotaWarning(
                    isExhausted: true,
                    message: "Your 5-hour rate limit quota is currently exhausted. Redeeming a reset will restore your quota immediately."
                )
            }
            return QuotaWarning(
                isExhausted: false,
                message: "You still have \(fiveHour.percentLeft)% of your 5-hour window left. Redeeming a reset now will discard that remaining quota."
            )
        }

        let leftRatio = snapshot.remainingRatio ?? snapshot.progressRatio.map { 1 - $0 }
        if let percentLeft = leftRatio.map({ Int(($0 * 100).rounded()) }) {
            if percentLeft <= 0 {
                return QuotaWarning(
                    isExhausted: true,
                    message: "Your rate limit quota is currently exhausted. Redeeming a reset will restore your quota immediately."
                )
            }
            return QuotaWarning(
                isExhausted: false,
                message: "You still have \(percentLeft)% of this window left. Redeeming a reset now will discard that remaining quota."
            )
        }

        return QuotaWarning(
            isExhausted: false,
            message: "Redeeming a reset now will discard any quota remaining in your current rate limit window."
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerView

            warningCallout

            if let active = activeGrant {
                activeGrantCard(active)
            }

            upcomingGrantsSection

            Divider()

            footerActions
        }
        .padding(18)
        .frame(width: snapshot.provider == .codex ? 480 : 390)
    }

    private var headerView: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "arrow.counterclockwise.circle.fill")
                .font(.system(size: 26))
                .foregroundStyle(quotaWarning.isExhausted ? Color.accentColor : Color.orange)

            VStack(alignment: .leading, spacing: 2) {
                Text("Redeem Rate Limit Reset")
                    .font(.headline)

                Text(accountDisplayName ?? snapshot.name)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()
        }
    }

    private var warningCallout: some View {
        let warning = quotaWarning
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: warning.isExhausted ? "info.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(warning.isExhausted ? Color.accentColor : Color.orange)
                .padding(.top, 1)

            Text(warning.message)
                .font(.system(size: 11))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            (warning.isExhausted ? Color.accentColor : Color.orange).opacity(0.10),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke((warning.isExhausted ? Color.accentColor : Color.orange).opacity(0.25), lineWidth: 1)
        )
    }

    private func activeGrantCard(_ grant: ResetGrantItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("REDEEMING NOW")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.secondary)

                Spacer()

                Text("1 credit")
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                    .foregroundStyle(Color.accentColor)
            }

            HStack(spacing: 8) {
                Image(systemName: grant.kind == .fable ? "sparkles" : "bolt.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(grant.kind == .fable ? Color.purple : Color.accentColor)

                Text(grant.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                    .help(grant.title)

                Spacer()
            }

            HStack(spacing: 12) {
                Label {
                    Text("Clears: \(grant.clearsDescription)")
                        .font(.system(size: 11))
                } icon: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 9.5))
                }
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help("Clears: \(grant.clearsDescription)")

                Spacer()

                if grant.expiry != nil || snapshot.provider == .codex {
                    Label {
                        Text("Expires \(resetGrantExpiryText(for: grant.expiry, provider: snapshot.provider))")
                            .font(.system(size: 10.5))
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "clock")
                            .font(.system(size: 9.5))
                    }
                    .foregroundStyle(.secondary)
                    .help("Expires \(resetGrantExpiryText(for: grant.expiry, provider: snapshot.provider))")
                }
            }
        }
        .padding(11)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.accentColor.opacity(0.28), lineWidth: 1)
        )
    }

    private var upcomingGrantsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("NEXT IN QUEUE")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.secondary)

                Spacer()

                if !upcomingGrants.isEmpty {
                    let totalUpcoming = upcomingGrants.reduce(0) { $0 + $1.count }
                    Text("\(totalUpcoming) upcoming")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.tertiary)
                }
            }

            if upcomingGrants.isEmpty {
                HStack {
                    Spacer()
                    Text("No further reset credits queued.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .background(Color.primary.opacity(0.02), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                tableOfUpcomingGrants
            }
        }
    }

    private var tableOfUpcomingGrants: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Credit")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text("Clears")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 86, alignment: .leading)

                Text("Status")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 74, alignment: .leading)

                Text("Expires")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: snapshot.provider == .codex ? 130 : 78, alignment: .trailing)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)

            Divider()

            ScrollView {
                VStack(spacing: 2) {
                    ForEach(upcomingGrants) { grant in
                        HStack(spacing: 6) {
                            HStack(spacing: 4) {
                                Text(grant.title)
                                    .font(.system(size: 11, weight: .medium))
                                    .lineLimit(1)
                                if grant.count > 1 {
                                    Text("×\(grant.count)")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .help(grant.title)

                            Text(grant.clearsDescription)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .frame(width: 86, alignment: .leading)
                                .help("Clears: \(grant.clearsDescription)")

                            statusPill(for: grant)
                                .frame(width: 74, alignment: .leading)
                                .help(grant.statusDescription)

                            Text(snapshot.provider == .codex
                                 ? resetGrantExpiryText(for: grant.expiry, provider: .codex)
                                 : compactExpiry(for: grant.expiry))
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(snapshot.provider == .codex ? nil : 1)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(width: snapshot.provider == .codex ? 130 : 78, alignment: .trailing)
                                .help(grant.expiry.map { "Expires \(resetDescription(for: $0))" }
                                      ?? (snapshot.provider == .codex ? "Not provided" : "No expiration date"))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                    }
                }
            }
            .frame(maxHeight: 120)
        }
        .background(Color.primary.opacity(0.02), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }

    private func statusPill(for grant: ResetGrantItem) -> some View {
        let needsLimit = grant.requiresLimit && !grant.atLimit
        let text = needsLimit ? "Needs limit" : "Queued"
        return Text(text)
            .font(.system(size: 9, weight: .medium))
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1.5)
            .background(
                needsLimit ? Color.orange.opacity(0.14) : Color.primary.opacity(0.06),
                in: RoundedRectangle(cornerRadius: 3.5, style: .continuous)
            )
            .foregroundStyle(needsLimit ? Color.orange : Color.secondary)
    }

    private func compactExpiry(for date: Date?) -> String {
        guard let date else { return "—" }
        let full = resetDescription(for: date)
        return compactResetDescription(full) ?? full
    }

    private var footerActions: some View {
        HStack(spacing: 10) {
            Button("Cancel") {
                onCancel()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)

            Spacer()

            Button("Redeem reset") {
                let id = targetGrantID
                onConfirm(id)
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .tint(quotaWarning.isExhausted ? Color.accentColor : Color.red)
            .keyboardShortcut(.defaultAction)
        }
    }
}

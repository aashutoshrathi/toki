import Foundation

func emailIdentifier(in json: [String: Any]) -> String? {
    if let email = firstString(in: json, keys: ["email", "accountEmail", "account_email"]),
       email.contains("@") {
        return email
    }

    if let username = firstString(in: json, keys: ["preferred_username", "username", "login"]),
       username.contains("@") {
        return username
    }

    for tokenKey in ["accessToken", "idToken", "identityToken"] {
        guard let token = firstString(in: json, keys: [tokenKey]),
              let claims = jwtPayload(token) else {
            continue
        }
        if let email = firstString(in: claims, keys: ["email", "preferred_username", "username", "upn"]),
           email.contains("@") {
            return email
        }
    }

    return nil
}

func emailAccountInfo(_ email: String?) -> [MetricLine] {
    guard let email, email.contains("@") else { return [] }
    return [MetricLine(label: "Email", value: email)]
}

func emailAddress(in snapshot: AccountSnapshot) -> String? {
    if let email = snapshot.accountInfo.first(where: { $0.label == "Email" })?.value,
       email.contains("@") {
        return email
    }
    if snapshot.subtitle.contains("@") {
        return snapshot.subtitle
    }
    return nil
}

func organizationName(in snapshot: AccountSnapshot) -> String? {
    snapshot.accountInfo.first(where: { $0.label == "Org" })?.value
}

/// The one label that describes this Claude identity, or nil when the match is ambiguous.
/// Rename and discovery share this so a write and the next read agree on which workspace a
/// label belongs to.
func claudeLabelMatchIndex(
    email: String,
    organizationName: String?,
    organizationUUID: String?,
    labels: [AccountLabelConfig]
) -> Int? {
    let sameEmail = labels.indices.filter {
        labels[$0].email.caseInsensitiveCompare(email) == .orderedSame
    }
    if let organizationUUID, !organizationUUID.isEmpty {
        let uuidMatches = sameEmail.filter { labels[$0].organizationUuid == organizationUUID }
        return uuidMatches.count == 1 ? uuidMatches[0] : nil
    }
    if let organizationName, !organizationName.isEmpty {
        let nameMatches = sameEmail.filter {
            labels[$0].organizationName?.caseInsensitiveCompare(organizationName) == .orderedSame
        }
        // A UUID-only sibling is still a different workspace, so it blocks a name-only edit.
        let conflicting = sameEmail.contains {
            labels[$0].organizationUuid != nil
                || (labels[$0].organizationName != nil
                    && labels[$0].organizationName?.caseInsensitiveCompare(organizationName) != .orderedSame)
        }
        return nameMatches.count == 1 && !conflicting ? nameMatches[0] : nil
    }
    let unscoped = sameEmail.filter {
        labels[$0].organizationUuid == nil && labels[$0].organizationName == nil
    }
    return unscoped.count == 1 ? unscoped[0] : nil
}

/// Presentation is allowed to fall back: an existing email-only or name-only label should keep
/// naming the account even after discovery learns its UUID. Rename stays strict so a write
/// never edits a label that might belong to another workspace.
func claudeLabelPresentationIndex(
    email: String,
    organizationName: String?,
    organizationUUID: String?,
    labels: [AccountLabelConfig]
) -> Int? {
    let sameEmail = labels.indices.filter {
        labels[$0].email.caseInsensitiveCompare(email) == .orderedSame
    }
    if let organizationUUID, !organizationUUID.isEmpty {
        let uuidMatches = sameEmail.filter { labels[$0].organizationUuid == organizationUUID }
        if uuidMatches.count == 1 { return uuidMatches[0] }
    }
    if let organizationName, !organizationName.isEmpty {
        // A label already scoped to a different UUID is another workspace, even if its
        // display name happens to match.
        let nameMatches = sameEmail.filter {
            labels[$0].organizationUuid == nil
                && labels[$0].organizationName?.caseInsensitiveCompare(organizationName) == .orderedSame
        }
        if nameMatches.count == 1 { return nameMatches[0] }
    }
    let unscoped = sameEmail.filter {
        labels[$0].organizationUuid == nil && labels[$0].organizationName == nil
    }
    return unscoped.count == 1 ? unscoped[0] : nil
}

/// The label that names which workspace/home an account lives in, for the compact sub-cards a
/// grouped provider draws. Prefers an explicit organization, else the suffix of a generated
/// "Provider (workspace)" name (e.g. "Codex (work)" -> "work").
func workspaceLabel(in snapshot: AccountSnapshot) -> String? {
    if let org = organizationName(in: snapshot), !org.isEmpty {
        return org
    }
    let prefix = snapshot.provider.displayName
    guard snapshot.name.hasPrefix(prefix) else { return nil }
    let rest = snapshot.name.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
    guard rest.hasPrefix("("), rest.hasSuffix(")") else { return nil }
    let inner = rest.dropFirst().dropLast()
    return inner.isEmpty ? nil : String(inner)
}

func jwtPayload(_ token: String) -> [String: Any]? {
    let parts = token.split(separator: ".")
    guard parts.count >= 2 else { return nil }
    var payload = String(parts[1])
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    let padding = (4 - payload.count % 4) % 4
    payload += String(repeating: "=", count: padding)
    guard let data = Data(base64Encoded: payload),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return nil
    }
    return json
}

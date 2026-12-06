import Foundation


enum CommunicationEntryTarget: Equatable, Sendable {
    struct Email: Equatable, Sendable {
        let recipient: String
        let subject: String
        let body: String
    }
    case call(String), email(Email)

    static func recognizes(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return scheme == "tel" || scheme == "mailto" ||
            (scheme == "basstok" && ["call", "email"].contains(url.host ?? ""))
    }

    static func parse(_ url: URL) -> Self? {
        guard url.absoluteString.utf8.count <= 8192,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil, components.password == nil, components.port == nil,
              components.fragment == nil else { return nil }
        var fields: [String: String] = [:]
        for item in components.queryItems ?? [] {
            guard fields[item.name] == nil, let value = item.value else { return nil }
            fields[item.name] = value
        }
        let scheme = components.scheme?.lowercased()
        let custom = scheme == "basstok"
        if custom {
            guard components.path.isEmpty, components.percentEncodedHost == components.host else { return nil }
        } else {
            guard components.host == nil, scheme == "tel" || scheme == "mailto" else { return nil }
        }
        if scheme == "tel" || (custom && components.host == "call") {
            guard custom ? Set(fields.keys) == ["number"] : fields.isEmpty else { return nil }
            guard let input = custom ? fields["number"] : components.path,
                  input.hasPrefix("+"), input.utf8.count <= 64,
                  input.utf8.allSatisfy({ (48...57).contains($0) || [32, 43, 45, 46, 40, 41].contains($0) }),
                  let number = PhoneDialNumber(input, defaultRegion: nil).e164 else { return nil }
            return .call(number)
        }
        guard scheme == "mailto" || (custom && components.host == "email"),
              Set(fields.keys).isSubset(of: custom ? ["to", "subject", "body"] : ["subject", "body"]),
              let recipient = custom ? fields["to"] : components.path,
              let addresses = personalEmailRecipients(recipient), addresses.count == 1 else { return nil }
        let subject = fields["subject"] ?? "", body = fields["body"] ?? ""
        guard subject.utf8.count <= 256, body.utf8.count <= 4096,
              !subject.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !body.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && ![9, 10, 13].contains($0.value) }) else { return nil }
        return .email(.init(recipient: addresses[0], subject: subject, body: body))
    }
}

@MainActor
struct CommunicationEntryRequest: Identifiable {
    let id = UUID()
    let target: CommunicationEntryTarget
    let scope: PersonalPresentation.Scope
    let fence: AppState.PresentationPublicationFence
    let owner: MemberIdentity

    init?(_ target: CommunicationEntryTarget, state: AppState) {
        guard let owner = state.currentMemberIdentity, Self.allowed(target, state: state) else { return nil }
        self.target = target; self.owner = owner
        scope = state.personalPresentationScope; fence = state.presentationPublicationFence()
    }

    func isCurrent(in state: AppState) -> Bool {
        scope == state.personalPresentationScope && owner == state.currentMemberIdentity &&
            state.canPublishPresentation(fence) && Self.allowed(target, state: state)
    }

    private static func allowed(_ target: CommunicationEntryTarget, state: AppState) -> Bool {
        guard state.isAuthenticated, !state.phoneVerificationRequired, state.phoneEntryTermsVersion == nil,
              !state.accountPresentationUnavailable, state.phase == .ready,
              !state.showsAuthentication, !state.showsAccount, state.recoveryEntry == nil else { return false }
        if let phone = state.foregroundPhone,
           phone.call != nil || phone.outgoingNumber != nil || phone.message != nil || phone.cleanupFailed { return false }
        if case .call = target { return state.canPrepareTelephoneCall }
        return true
    }
}

import Foundation

enum MembershipAdmission: String, Codable, Sendable {
    case open
    case invitationRequired = "invitation_required"
}

enum AccountCreationPrivacy: String, Codable, CaseIterable, Sendable {
    case `public`
    case `private`
}

private struct InvitationKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

struct MembershipInvitation: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let issuedByMemberID: String
    let createdAt: Int64
    let expiresAt: Int64
    var expiry: Date { Date(timeIntervalSince1970: Double(expiresAt)) }

    enum CodingKeys: String, CodingKey {
        case id, issuedByMemberID = "issued_by_member_id", createdAt = "created_at", expiresAt = "expires_at"
    }

    init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: InvitationKey.self)
        guard Set(keys.allKeys.map(\.stringValue)) == ["id", "issued_by_member_id", "created_at", "expires_at"] else {
            throw BasstokTransportError.invalidResponse
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        issuedByMemberID = try values.decode(String.self, forKey: .issuedByMemberID)
        createdAt = try values.decode(Int64.self, forKey: .createdAt)
        expiresAt = try values.decode(Int64.self, forKey: .expiresAt)
        guard UUID(uuidString: id)?.uuidString.lowercased() == id,
              !issuedByMemberID.isEmpty, issuedByMemberID.utf8.count <= 128,
              !issuedByMemberID.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              createdAt > 0, createdAt <= 253_402_300_799 - 604_800,
              expiresAt == createdAt + 604_800 else { throw BasstokTransportError.invalidResponse }
    }
}

struct IssuedMembershipInvitation: Decodable, Sendable {
    let invitation: MembershipInvitation
    let token: String
    enum CodingKeys: String, CodingKey { case invitation, token }

    init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: InvitationKey.self)
        guard Set(keys.allKeys.map(\.stringValue)) == ["invitation", "token"] else { throw BasstokTransportError.invalidResponse }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        invitation = try values.decode(MembershipInvitation.self, forKey: .invitation)
        token = try values.decode(String.self, forKey: .token)
        guard GroupInvitationLink.validToken(token) else { throw BasstokTransportError.invalidResponse }
    }
}

struct GroupInvitationLink: Equatable, Identifiable, Sendable {
    let id = UUID()
    let origin: URL
    let token: String
    var url: URL { origin.appendingPathComponent("account").appending(queryItems: [.init(name: "invitation_token", value: token)]) }

    static func validToken(_ token: String) -> Bool {
        token.utf8.count == 64 && token.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func parse(_ url: URL) throws -> Self {
        guard url.absoluteString.utf8.count <= 2048,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", let host = parts.host, parts.port == nil,
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              parts.percentEncodedPath == "/account", let query = parts.queryItems,
              query.count == 1, query[0].name == "invitation_token", let token = query[0].value,
              validToken(token), parts.percentEncodedQuery == "invitation_token=" + token else {
            throw BasstokTransportError.invalidCommunityAddress
        }
        let origin = try BasstokAPI.normalizeCommunityAddress("https://" + host, allowLocalHTTP: false)
        let result = Self(origin: origin, token: token)
        guard result.url == url, origin.host != "basstok.com" else { throw BasstokTransportError.invalidCommunityAddress }
        return result
    }
}

struct PreparedGroupInvitation: Sendable {
    let link: GroupInvitationLink
    let target: AccountConnection
    let scope: PersonalPresentation.Scope
    let restoresMembership: Bool
}


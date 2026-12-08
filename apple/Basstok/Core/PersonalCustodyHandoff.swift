import CryptoKit
import Foundation


struct PersonalCustodyContext: Equatable, Sendable {
    let origin: URL
    let accountID: String
    let memberID: String
    let name: String
    let sessionIdentity: UUID

    func matches(_ other: Self) -> Bool {
        origin == other.origin && accountID == other.accountID &&
            memberID == other.memberID && sessionIdentity == other.sessionIdentity
    }
}

struct PersonalCustodyDestination: Sendable {
    let connection: AccountConnection
    let context: PersonalCustodyContext
    let api: BasstokAPI
    let requireCurrent: @Sendable () async throws -> Void
}

struct ImportedOutletConversationPage: Decodable, Sendable {
    struct Item: Decodable, Identifiable, Sendable {
        let id: String
        let title: String?
        let messageCount: Int
        enum CodingKeys: String, CodingKey { case id = "conversation_id", title, messageCount = "message_count" }
    }

    let importID: String
    let sourceSHA256: String
    let items: [Item]
    let nextAfter: String?
    enum CodingKeys: String, CodingKey {
        case importID = "import_id", sourceSHA256 = "source_sha256", items, nextAfter = "next_after"
    }

    static func validContinuation(_ cursor: String) -> Bool { custodyImportIdentifier(cursor) }

    func validate(after: String?) throws {
        guard custodyImportIdentifier(importID), custodyDigest(sourceSHA256), items.count <= 32,
              Set(items.map(\.id)).count == items.count,
              nextAfter.map({ Self.validContinuation($0) && $0 != after }) ?? true else {
            throw BasstokTransportError.invalidResponse
        }
        for item in items {
            _ = try selection(item.id)
        }
    }

    func selection(_ id: String) throws -> PersonalCustodySource {
        let selected = ImportedOutletConversationSelection(importID: importID, sourceSHA256: sourceSHA256, conversationID: id)
        guard selected.isValid, let item = items.first(where: { $0.id == id }), item.messageCount > 0 else {
            throw PersonalCustodyHandoffError.invalidSelection
        }
        return .conversation(selected)
    }
}

struct ImportedOutletConversationSelection: Encodable, Equatable, Sendable {
    let importID: String
    let sourceSHA256: String
    let conversationID: String
    enum CodingKeys: String, CodingKey {
        case importID = "import_id", sourceSHA256 = "source_sha256", conversationID = "conversation_id"
    }

    var isValid: Bool {
        custodyImportIdentifier(importID) && custodyImportIdentifier(conversationID) && custodyDigest(sourceSHA256)
    }
}

struct AuthoredContributionSelection: Codable, Equatable, Sendable {
    let storyID: String
    let replyID: String?
    enum CodingKeys: String, CodingKey { case storyID = "story_id", replyID = "reply_id" }

    var isValid: Bool {
        custodyReference(storyID) && storyID != "index" && (replyID.map(custodyReference) ?? true)
    }
}

enum PersonalCustodySource: Equatable, Sendable {
    case conversation(ImportedOutletConversationSelection)
    case contribution(AuthoredContributionSelection)

    var isValid: Bool {
        switch self {
        case let .conversation(value): value.isValid
        case let .contribution(value): value.isValid
        }
    }
}

struct ReviewedContributionText: Equatable, Sendable {
    let bodySHA256: String
    let title: String?

    init(body: String, title: String?) {
        bodySHA256 = SHA256.hash(data: Data(body.utf8)).map { String(format: "%02x", $0) }.joined()
        self.title = title
    }
}

struct PersonalCustodyItem: Sendable {
    let selection: PersonalCustodySource
    let title: String?
    let excerpt: String?
    let messageCount: Int?
    let text: ReviewedContributionText?

    init(conversation: ImportedOutletConversationPage.Item, in page: ImportedOutletConversationPage) throws {
        selection = try page.selection(conversation.id)
        title = conversation.title
        excerpt = nil
        messageCount = conversation.messageCount
        text = nil
    }

    init(contribution: AuthoredContributionSelection, storyTitle: String, body: String) {
        selection = .contribution(contribution)
        title = storyTitle
        excerpt = String(body.prefix(320))
        messageCount = nil
        text = ReviewedContributionText(body: body, title: contribution.replyID == nil ? storyTitle : nil)
    }

    func review(outlet: PersonalCustodyContext, destination: PersonalCustodyContext) throws -> PersonalCustodyReview {
        try PersonalCustodyReview(outlet: outlet, destination: destination, source: selection, text: text)
    }
}

enum PersonalCustodyReceipt: Sendable {
    case conversation(Chat)
    case contribution(AuthoredContributionArchive)
}

struct PersonalCustodyReview: Sendable {
    let outlet: PersonalCustodyContext
    let destination: PersonalCustodyContext
    let source: PersonalCustodySource
    let text: ReviewedContributionText?

    init(outlet: PersonalCustodyContext, destination: PersonalCustodyContext, source: PersonalCustodySource,
         text: ReviewedContributionText? = nil) throws {
        guard outlet.accountID != destination.accountID, outlet.origin != destination.origin,
              [outlet, destination].allSatisfy(Self.validContext), source.isValid else {
            throw PersonalCustodyHandoffError.invalidSelection
        }
        switch source {
        case .conversation:
            guard text == nil else { throw PersonalCustodyHandoffError.invalidSelection }
        case let .contribution(selection):
            guard let text, (text.title == nil) == (selection.replyID != nil) else {
                throw PersonalCustodyHandoffError.invalidSelection
            }
        }
        self.outlet = outlet
        self.destination = destination
        self.source = source
        self.text = text
    }

    private static func validContext(_ value: PersonalCustodyContext) -> Bool {
        value.origin.scheme == "https" && value.origin.host != nil &&
        value.origin.user == nil && value.origin.password == nil &&
        value.origin.query == nil && value.origin.fragment == nil &&
        (value.origin.path.isEmpty || value.origin.path == "/") &&
        custodyReference(value.accountID) && custodyReference(value.memberID) &&
        custodyReference(value.name)
    }
}

enum PersonalCustodyHandoffError: Error, Equatable {
    case invalidSelection
    case contextChanged
    case invalidCode
    case revisionChanged
    case unconfirmed(resultID: String)
}

struct PersonalCustodyGrant: Decodable, Sendable {
    private let code: String
    let resultID: String
    private let bodySHA256: String?
    private let title: String?
    enum CodingKeys: String, CodingKey { case code, resultID = "result_id", bodySHA256 = "body_sha256", title }

    var request: [String: String] { ["code": code] }

    func check(_ review: PersonalCustodyReview) throws {
        guard custodyDigest(code) else { throw PersonalCustodyHandoffError.invalidCode }
        switch review.source {
        case .conversation:
            guard UUID(uuidString: resultID)?.uuidString.lowercased() == resultID else {
                throw PersonalCustodyHandoffError.invalidSelection
            }
        case .contribution:
            guard custodyDigest(resultID) else { throw PersonalCustodyHandoffError.invalidSelection }
            guard bodySHA256 == review.text?.bodySHA256, title == review.text?.title else {
                throw PersonalCustodyHandoffError.revisionChanged
            }
        }
    }
}

// The caller creates this operation after explicit confirmation. These
// closures retain exact origin-qualified sessions and a presentation fence.
struct PersonalCustodyHandoff<Result: Sendable>: Sendable {
    let currentOutlet: @Sendable () async throws -> PersonalCustodyContext
    let currentDestination: @Sendable () async throws -> PersonalCustodyContext
    let recheckPresentation: @Sendable () async throws -> Void
    let authorize: @Sendable (PersonalCustodyReview) async throws -> PersonalCustodyGrant
    let redeem: @Sendable (PersonalCustodyGrant, PersonalCustodyReview) async throws -> Result

    func confirm(_ review: PersonalCustodyReview) async throws -> Result {
        try await recheck(review)
        let grant = try await authorize(review)
        try grant.check(review)
        try await recheck(review)
        let result: Result
        do {
            result = try await redeem(grant, review)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let rejected = error as? BasstokAPIError, [400, 401, 403, 404, 409].contains(rejected.status) {
                throw error
            }
            try await recheck(review)
            throw PersonalCustodyHandoffError.unconfirmed(resultID: grant.resultID)
        }
        try await recheck(review)
        return result
    }

    private func recheck(_ review: PersonalCustodyReview) async throws {
        try Task.checkCancellation()
        try await recheckPresentation()
        async let outlet = currentOutlet()
        async let destination = currentDestination()
        let (currentOutlet, currentDestination) = try await (outlet, destination)
        guard review.outlet.matches(currentOutlet), review.destination.matches(currentDestination) else {
            throw PersonalCustodyHandoffError.contextChanged
        }
        try await recheckPresentation()
        try Task.checkCancellation()
    }
}

struct PersonalCustodyJourney: Sendable {
    let outlet: PersonalCustodyDestination
    let destination: PersonalCustodyDestination
    let review: PersonalCustodyReview

    init(outlet: PersonalCustodyDestination, destination: PersonalCustodyDestination, item: PersonalCustodyItem) throws {
        self.outlet = outlet
        self.destination = destination
        review = try item.review(outlet: outlet.context, destination: destination.context)
    }

    func requireCurrent() async throws {
        try await outlet.requireCurrent()
        try await destination.requireCurrent()
    }

    func confirm() async throws -> PersonalCustodyReceipt {
        let handoff = PersonalCustodyHandoff<PersonalCustodyReceipt>(
            currentOutlet: { try await outlet.api.personalCustodyContext() },
            currentDestination: { try await destination.api.personalCustodyContext() },
            recheckPresentation: { try await requireCurrent() },
            authorize: { try await outlet.api.authorizePersonalCustody($0) },
            redeem: { grant, review in
                switch review.source {
                case .conversation: return .conversation(try await destination.api.claimOutletConversation(grant, review: review))
                case .contribution: return .contribution(try await destination.api.copyAuthoredContribution(grant, review: review))
                }
            })
        return try await handoff.confirm(review)
    }

    func inspect(_ id: String) async throws -> PersonalCustodyReceipt {
        try await requireCurrent()
        let currentOutlet = try await outlet.api.personalCustodyContext()
        let currentDestination = try await destination.api.personalCustodyContext()
        guard review.outlet.matches(currentOutlet), review.destination.matches(currentDestination) else {
            throw PersonalCustodyHandoffError.contextChanged
        }
        let result: PersonalCustodyReceipt
        switch review.source {
        case .conversation:
            result = .conversation(try await destination.api.readClaimedConversation(id, owner: review.destination))
        case let .contribution(source):
            let copy = try await destination.api.readAuthoredContribution(id, owner: review.destination)
            guard copy.source == source, copy.authority == MemberIdentity(accountID: review.outlet.accountID,
                    memberID: review.outlet.memberID), ReviewedContributionText(body: copy.body, title: copy.title) == review.text else {
                throw BasstokTransportError.invalidResponse
            }
            result = .contribution(copy)
        }
        try await requireCurrent()
        return result
    }
}

func custodyReference(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 256 &&
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
}

private func custodyImportIdentifier(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 128 && value.utf8.allSatisfy { byte in
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
    }
}

func custodyDigest(_ value: String) -> Bool {
    value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

struct AuthoredContributionArchive: Decodable, Equatable, Sendable {
    struct Attachment: Decodable, Equatable, Sendable {
        let id: String
        let name: String
        let mediaType: String
        let size: UInt64
        let sha256: String
        enum CodingKeys: String, CodingKey { case id, name, mediaType = "media_type", size, sha256 }
    }

    let id: String
    let authority: MemberIdentity
    let owner: MemberIdentity
    let source: AuthoredContributionSelection
    let title: String?
    let coverLine: String?
    let body: String
    let attachments: [Attachment]
    enum CodingKeys: String, CodingKey { case id, authority, owner, source, title, coverLine = "cover_line", body, attachments }
}

struct PersonalCustodyAttachmentFile: Sendable {
    let directory: URL
    let url: URL

    static func prepare(_ attachment: AuthoredContributionArchive.Attachment, from archive: AuthoredContributionArchive,
                        in destination: PersonalCustodyDestination,
                        reviewCheck: @escaping @Sendable () async throws -> Void = {}) async throws -> Self {
        try await reviewCheck()
        try await destination.requireCurrent()
        return try await prepare(name: attachment.name) { url in
            try await destination.api.writeContributionAttachment(attachment, in: archive, owner: destination.context,
                to: url) {
                    try await reviewCheck()
                    try await destination.requireCurrent()
                }
        }
    }

    static func prepare(name suggestedName: String, write: @Sendable (URL) async throws -> Void) async throws -> Self {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            var name = String(suggestedName.filter { character in
                character != "/" && character != ":" && character != "\\" &&
                    !character.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            }.prefix(180))
            while name.utf8.count > 180 { name.removeLast() }
            if name == "." || name == ".." || name.trimmingCharacters(in: .whitespaces).isEmpty { name = "Attachment" }
            let url = directory.appendingPathComponent(name, isDirectory: false)
            try Data().write(to: url, options: [.completeFileProtection])
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            try await write(url)
            try Task.checkCancellation()
            return Self(directory: directory, url: url)
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}

struct AuthoredContributionArchivePage: Decodable, Equatable, Sendable {
    let items: [String]
    let nextAfter: String?
    enum CodingKeys: String, CodingKey { case items, nextAfter = "next_after" }
}

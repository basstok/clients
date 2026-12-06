import Foundation

struct IncomingShareChat: Decodable, Equatable, Identifiable, Sendable {
    struct Participant: Decodable, Equatable, Sendable { let member: IncomingShareOwner }
    struct Person: Decodable, Equatable, Sendable {
        let member: IncomingShareOwner
        let displayName: String
        enum CodingKeys: String, CodingKey { case member, displayName = "display_name" }
    }
    struct Form: Decodable, Equatable, Sendable {
        let type: String
        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            type = try fields.decode(String.self, forKey: .type)
            guard ["live", "imported_history"].contains(type) else { throw IncomingShareError.invalidInput }
        }
        enum CodingKeys: String, CodingKey { case type }
    }
    let chatID: String
    let ownerAccountID: String
    let title: String?
    let participants: [Participant]
    let people: [Person]
    let form: Form
    var id: String { ownerAccountID + "/" + chatID }
    enum CodingKeys: String, CodingKey {
        case chatID = "id", ownerAccountID = "owner_account_id", title, participants, people = "participant_members", form
    }
    func valid(for owner: IncomingShareOwner) -> Bool {
        IncomingShareOwner.validID(chatID) && IncomingShareOwner.validID(ownerAccountID) &&
            (1...32).contains(participants.count) && participants.allSatisfy { $0.member.valid } &&
            Set(participants.map(\.member)).count == participants.count && participants.contains { $0.member == owner } &&
            people.count <= 32 && Set(people.map(\.member)).count == people.count &&
            people.allSatisfy { person in participants.contains { $0.member == person.member } &&
                !person.displayName.isEmpty && person.displayName.utf8.count <= 256 && !person.displayName.contains("\0") } &&
            (title?.utf8.count ?? 0) <= 256
    }
    func label(for owner: IncomingShareOwner) -> String {
        if let title, !title.isEmpty { return title }
        let names = people.filter { $0.member != owner }.map(\.displayName)
        return names.isEmpty ? localized("You") : names.joined(separator: ", ")
    }
}

struct IncomingShareChatPage: Decodable, Sendable {
    let items: [IncomingShareChat]
    let nextOffset: UInt64?
    enum CodingKeys: String, CodingKey { case items, nextOffset = "next_offset" }
}

struct IncomingSharePerson: Equatable, Identifiable, Sendable {
    let member: IncomingShareOwner
    let name: String
    let ownerAccountID: String
    let chatID: String
    var id: IncomingShareOwner { member }
}

struct IncomingSharePeoplePage: Sendable {
    let items: [IncomingSharePerson]
    let nextCursor: String?
    static func decode(_ data: Data) throws -> Self {
        guard let page = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(page.keys).isSubset(of: ["items", "next_cursor"]), let rows = page["items"] as? [[String: Any]], rows.count <= 50 else { throw IncomingShareError.invalidInput }
        let cursor = page["next_cursor"] as? String
        guard page["next_cursor"] == nil || cursor.map({ !$0.isEmpty && $0.utf8.count <= 4096 }) == true else { throw IncomingShareError.invalidInput }
        var people: [IncomingSharePerson] = []
        for row in rows {
            guard let target = row["target"] as? [String: Any], let type = target["type"] as? String,
                  ["phone", "email", "member"].contains(type), let actions = row["actions"] as? [String],
                  Set(actions).count == actions.count, Set(actions).isSubset(of: ["call", "email", "sms", "fax", "basstok_message"]) else { throw IncomingShareError.invalidInput }
            guard type == "member" else {
                guard !actions.contains("basstok_message"), row["chat"] == nil else { throw IncomingShareError.invalidInput }
                continue
            }
            guard actions.allSatisfy({ $0 == "basstok_message" }) else { throw IncomingShareError.invalidInput }
            if !actions.contains("basstok_message") { continue }
            guard Set(target.keys) == ["type", "member"], let identity = target["member"] as? [String: Any],
                  Set(identity.keys) == ["account_id", "member_id"], let accountID = identity["account_id"] as? String,
                  let memberID = identity["member_id"] as? String, let name = row["display_name"] as? String,
                  !name.isEmpty, name.utf8.count <= 512, !name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
                  let chat = row["chat"] as? [String: String], Set(chat.keys) == ["owner_account_id", "chat_id"],
                  let owner = chat["owner_account_id"], let identifier = chat["chat_id"],
                  IncomingShareOwner.validID(accountID), IncomingShareOwner.validID(memberID),
                  IncomingShareOwner.validID(owner), IncomingShareOwner.validID(identifier) else { throw IncomingShareError.invalidInput }
            let person = IncomingSharePerson(member: .init(accountID: accountID, memberID: memberID), name: name, ownerAccountID: owner, chatID: identifier)
            if let index = people.firstIndex(where: { $0.id == person.id }) { people[index] = person } else { people.append(person) }
        }
        return Self(items: people, nextCursor: cursor)
    }
}

private final class IncomingShareRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}


actor IncomingShareClient {
    let context: IncomingShareContext
    private let readContext: @Sendable () throws -> IncomingShareContext?
    private let session: URLSession
    private var submitted = false

    init(context: IncomingShareContext, configuration: URLSessionConfiguration = .ephemeral,
         readContext: @escaping @Sendable () throws -> IncomingShareContext?) {
        self.context = context; self.readContext = readContext
        configuration.httpCookieStorage = nil; configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30; configuration.timeoutIntervalForResource = 90
        session = URLSession(configuration: configuration, delegate: IncomingShareRedirects(), delegateQueue: nil)
    }

    func check() throws {
        try Task.checkCancellation()
        guard try readContext() == context else { throw IncomingShareError.stale }
    }
    private func request(_ path: String, method: String = "GET", query: [URLQueryItem] = [], body: Data? = nil,
                         contentType: String = "application/json", id: UUID? = nil, maximum: Int = 4 * 1024 * 1024) async throws -> Data {
        try check()
        var components = URLComponents(url: context.origin.appendingPathComponent("api/v1/" + path), resolvingAgainstBaseURL: false)!
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw IncomingShareError.invalidInput }
        var request = URLRequest(url: url)
        request.httpMethod = method; request.httpBody = body
        request.setValue("Bearer " + context.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(AppLocalization.languageCode, forHTTPHeaderField: "Accept-Language")
        request.setValue("apple", forHTTPHeaderField: "X-Basstok-Platform")
        if body != nil { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        if let id { request.setValue(id.uuidString.lowercased(), forHTTPHeaderField: "Idempotency-Key") }
        let (stream, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse, response.url == url,
              response.expectedContentLength <= maximum else { throw IncomingShareError.invalidInput }
        var bytes = Data()
        for try await byte in stream {
            guard bytes.count < maximum else { throw IncomingShareError.tooLarge }
            bytes.append(byte)
        }
        try check()
        guard (200...299).contains(response.statusCode) else { throw IncomingShareError.rejected(response.statusCode) }
        return bytes
    }
    func validateOwner() async throws {
        struct Account: Decodable { let account_id: String; let authentication_origin: URL }
        let account = try JSONDecoder().decode(Account.self, from: await request("context", maximum: 8192))
        guard account.account_id == context.owner.accountID,
              IncomingShareContext.normalizedOrigin(account.authentication_origin) == context.origin else { throw IncomingShareError.unavailable }
        struct Principal: Decodable { let member_id: String; let admitted: Bool }
        let value = try JSONDecoder().decode(Principal.self, from: await request("auth/session", maximum: 4096))
        guard value.member_id == context.owner.memberID, value.admitted else { throw IncomingShareError.unavailable }
    }
    func chats(offset: UInt64 = 0) async throws -> IncomingShareChatPage {
        let page = try JSONDecoder().decode(IncomingShareChatPage.self, from: await request("chats", query: [
            .init(name: "offset", value: String(offset)), .init(name: "limit", value: "10")], maximum: 8 * 1024 * 1024))
        guard page.items.count <= 10, Set(page.items.map(\.id)).count == page.items.count,
              page.items.allSatisfy({ $0.valid(for: context.owner) }), page.nextOffset.map({ $0 > offset }) ?? true else { throw IncomingShareError.invalidInput }
        return page
    }
    func authorize(_ chat: IncomingShareChat) async throws -> IncomingShareChat {
        guard chat.valid(for: context.owner), chat.form.type == "live" else { throw IncomingShareError.unavailable }
        return try await authorize(chatID: chat.chatID, ownerAccountID: chat.ownerAccountID)
    }
    func recipients(query: String, cursor: String? = nil) async throws -> IncomingSharePeoplePage {
        guard query.utf8.count <= 256, !query.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
              cursor.map({ !$0.isEmpty && $0.utf8.count <= 4096 }) ?? true else { throw IncomingShareError.invalidInput }
        var parameters = [URLQueryItem(name: "view", value: "recipients"), .init(name: "hidden", value: "false"), .init(name: "limit", value: "50")]
        if !query.isEmpty { parameters.append(.init(name: "query", value: query)) }
        if let cursor { parameters.append(.init(name: "cursor", value: cursor)) }
        let page = try IncomingSharePeoplePage.decode(await request("member-access/contact-directory", query: parameters))
        guard page.nextCursor == nil || page.nextCursor != cursor else { throw IncomingShareError.invalidInput }
        return page
    }
    func authorize(_ person: IncomingSharePerson) async throws -> IncomingShareChat {
        try await authorize(chatID: person.chatID, ownerAccountID: person.ownerAccountID, expectedMember: person.member)
    }
    private func authorize(chatID: String, ownerAccountID: String, expectedMember: IncomingShareOwner? = nil) async throws -> IncomingShareChat {
        guard IncomingShareOwner.validID(chatID), IncomingShareOwner.validID(ownerAccountID) else { throw IncomingShareError.invalidInput }
        let query = [URLQueryItem(name: "owner_account_id", value: ownerAccountID)]
        let current = try JSONDecoder().decode(IncomingShareChat.self, from: await request("chats/" + chatID, query: query))
        guard current.chatID == chatID, current.ownerAccountID == ownerAccountID,
              current.valid(for: context.owner), current.form.type == "live",
              expectedMember.map({ peer in current.participants.contains { $0.member == peer } }) ?? true else { throw IncomingShareError.unavailable }
        // Ordinary Message authority comes from the current Chat and server admission/blocking checks.
        // Accepted Connections are an additional Call requirement, not a Message prerequisite.
        return current
    }
    func send(_ payload: IncomingSharePayload, body: String, chat selected: IncomingShareChat?) async throws {
        guard !submitted, payload.valid, body.utf8.count <= IncomingSharePayload.maximumTextBytes,
              !body.contains("\0"), !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || payload.file != nil else { throw IncomingShareError.invalidInput }
        submitted = true
        try await validateOwner()
        let chat: IncomingShareChat
        if let selected { chat = try await authorize(selected) }
        else {
            let input = try JSONSerialization.data(withJSONObject: ["participant_ids": [context.owner.memberID]])
            let created = try JSONDecoder().decode(IncomingShareChat.self, from: await request("chats", method: "POST", body: input, id: UUID()))
            guard created.ownerAccountID == context.owner.accountID, created.participants.map(\.member) == [context.owner],
                  created.title == nil else { throw IncomingShareError.invalidInput }
            chat = try await authorize(created)
        }
        var assetIDs: [String] = []
        if let file = payload.file {
            let bytes = try file.bytes()
            let result = try await request("assets", method: "POST", query: [
                .init(name: "owner_account_id", value: chat.ownerAccountID), .init(name: "chat_id", value: chat.chatID),
                .init(name: "name", value: file.name), .init(name: "media_type", value: file.mediaType)],
                body: bytes, contentType: "application/octet-stream", id: UUID(), maximum: 8192)
            struct Asset: Decodable { let id: String; let name: String; let media_type: String; let size: UInt64; let sha256: String }
            let asset = try JSONDecoder().decode(Asset.self, from: result)
            guard IncomingShareOwner.validID(asset.id), asset.name == file.name, asset.media_type == file.mediaType,
                  asset.size == file.size, asset.sha256 == file.sha256 else { throw IncomingShareError.invalidInput }
            assetIDs = [asset.id]
            _ = try await authorize(chat)
        }
        let input = try JSONSerialization.data(withJSONObject: ["body": body.trimmingCharacters(in: .whitespacesAndNewlines), "asset_ids": assetIDs])
        let result = try await request("chats/" + chat.chatID + "/messages", method: "POST",
            query: [.init(name: "owner_account_id", value: chat.ownerAccountID)], body: input, id: UUID(), maximum: 512 * 1024)
        struct Authorship: Decodable { let type: String; let account_id: String; let member_id: String }
        struct Message: Decodable { let id: String; let authorship: Authorship }
        let message = try JSONDecoder().decode(Message.self, from: result)
        guard IncomingShareOwner.validID(message.id), message.authorship.type == "member",
              message.authorship.account_id == context.owner.accountID, message.authorship.member_id == context.owner.memberID else { throw IncomingShareError.unconfirmed }
    }
}

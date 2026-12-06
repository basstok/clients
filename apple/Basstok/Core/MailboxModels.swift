import Foundation

// These are current account
// presentations, independent of the composer's chosen sending identity.
enum MailboxEmailAccount: Identifiable {
    case basstok(address: String)
    case receiving(MailboxReceiving.Connection, sender: EmailSending.Sender?)
    case sending(EmailSending.Sender)

    var id: String {
        switch self {
        case .basstok: "basstok"
        case let .receiving(connection, _): "receiving:" + connection.connectionID
        case let .sending(sender): "sending:" + sender.connectionID
        }
    }
    var address: String {
        switch self {
        case let .basstok(address): address
        case let .receiving(connection, _): connection.address
        case let .sending(sender): sender.address
        }
    }

    // The included account uses its
    // owner's existing public name/handle, never a provider or login rename.
    func displayTitle(name: String?, handle: String?) -> String {
        guard case .basstok = self else { return address }
        if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return name }
        if let handle, !handle.isEmpty, handle != "personal" { return "@" + handle }
        return address
    }

    static func current(mailbox: Mailbox, managed: ManagedEmailState?, receiving: MailboxReceiving?, sending: EmailSending?) -> [Self] {
        var result: [Self] = []
        if let managed {
            if managed.mailboxID == mailbox.id, let address = managed.address { result.append(.basstok(address: address)) }
        } else if let sender = sending?.senders.first(where: { $0.method == .basstok }) {
            result.append(.basstok(address: sender.address))
        }
        var pairedSender: EmailSending.Sender?
        if let connection = receiving?.connection {
            pairedSender = sending?.senders.first {
                guard $0.address == connection.address else { return false }
                switch connection.method {
                case .imap: return $0.method == .smtp
                case .google: return $0.method == .google
                case .microsoft: return $0.method == .microsoft
                }
            }
            result.append(.receiving(connection, sender: pairedSender))
        }
        result += (sending?.senders ?? []).filter { $0.method != .basstok && $0.connectionID != pairedSender?.connectionID }.map(Self.sending)
        return result
    }
}


// A readiness read may precede allocation. Only an unresolved initial choice
// can be seeded later; editing and restored identities remain exact.
struct MailboxSenderSelection {
    private enum Choice { case initial, fixed(String) }
    private var choice: Choice = .initial

    var connectionID: String {
        if case let .fixed(identity) = choice { return identity }
        return ""
    }
    var needsInitialChoice: Bool {
        if case .initial = choice { return true }
        return false
    }
    mutating func restore(_ identity: String) { choice = .fixed(identity) }
    mutating func choose(_ identity: String, from sending: EmailSending?) {
        guard let sending, sending.canManage,
              sending.senders.contains(where: { $0.connectionID == identity && $0.canSend }) else { return }
        choice = .fixed(identity)
    }
    mutating func resolve(from sending: EmailSending, reply: Email?) {
        guard case .initial = choice else { return }
        let identity = sending.initialConnectionID(reply: reply)
        if !identity.isEmpty { choice = .fixed(identity) }
    }
}


enum EmailUnsubscribeStatus: String, Codable, Equatable, Sendable {
    case unconfirmed, requested, failed

    var text: String {
        switch self {
        case .requested: localized("Unsubscribe requested. The sender may take time to stop email.")
        case .failed: localized("The sender did not accept the unsubscribe request.")
        case .unconfirmed: localized("Request not confirmed. It may have reached the sender and will not be retried.")
        }
    }
}

struct EmailUnsubscribeAttempt: Codable, Equatable, Sendable {
    let status: EmailUnsubscribeStatus
    let attemptedAtMS: Int64
    enum CodingKeys: String, CodingKey { case status, attemptedAtMS = "attempted_at_ms" }
}

struct EmailUnsubscribeView: Codable, Equatable, Sendable {
    let available: Bool
    let host: String
    let sourceSHA256: String
    let attempt: EmailUnsubscribeAttempt?
    enum CodingKeys: String, CodingKey { case available, host, sourceSHA256 = "source_sha256", attempt }

    var isValid: Bool {
        let digestValid = sourceSHA256.utf8.count == 64 && sourceSHA256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        return host.utf8.count <= 253 && host.utf8.allSatisfy { $0 > 32 && $0 < 127 } &&
            (sourceSHA256.isEmpty || digestValid) &&
            (!available || (digestValid && !host.isEmpty && attempt == nil)) &&
            (attempt.map { digestValid && $0.attemptedAtMS > 0 && $0.attemptedAtMS <= 253402300799999 } ?? true)
    }
}


struct MailboxLocator: Codable, Equatable, Hashable, Sendable {
    let accountID: String
    let mailboxID: String
    enum CodingKeys: String, CodingKey { case accountID = "account_id", mailboxID = "mailbox_id" }
}


enum MailboxOAuthProvider: String, Decodable, Sendable {
    case google, microsoft
    var title: String { self == .google ? "Google" : "Microsoft" }
    var accountTitle: String { self == .google ? "Google (Gmail)" : "Microsoft (Outlook/Microsoft 365)" }
    var authorizationHost: String { self == .google ? "accounts.google.com" : "login.microsoftonline.com" }
    var authorizationPath: String { self == .google ? "/o/oauth2/v2/auth" : "/common/oauth2/v2.0/authorize" }
}

struct MailboxAuthorization: Decodable, Equatable, Sendable {
    enum Stage: String, Decodable { case awaitingProvider = "awaiting_provider", ready, exchanging }
    let id: String
    let provider: MailboxOAuthProvider
    let address: String?
    let sending: Bool
    let stage: Stage
    let expiresAt: UInt64
    let authorizeURL: URL?
    let returnURL: URL
    enum CodingKeys: String, CodingKey {
        case id, provider, address, sending, stage, expiresAt = "expires_at", authorizeURL = "authorize_url", returnURL = "return_url"
    }
    // Validate the complete returned browser contract before opening any URL.
    func isValid(origin: URL) -> Bool {
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        guard id.utf8.count == 43, id.unicodeScalars.allSatisfy(unreserved.contains),
              address == nil || address.flatMap(newMessageEmailAddress) == address,
              expiresAt > 0, expiresAt <= 253402300799,
              returnURL.absoluteString.utf8.count <= 2048,
              let destination = URLComponents(url: returnURL, resolvingAgainstBaseURL: false),
              destination.scheme == "https", destination.user == nil, destination.password == nil,
              destination.port == nil, destination.query == nil, destination.fragment == nil,
              destination.host == "basstok.com" || destination.host == origin.host,
              destination.path == "/oauth/mailbox/" + provider.rawValue + "/return" else { return false }
        if stage != .awaitingProvider { return authorizeURL == nil || authorizeURL?.absoluteString.isEmpty == true }
        guard let authorizeURL, authorizeURL.absoluteString.utf8.count <= 8192, let url = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false),
              url.scheme == "https", url.host == provider.authorizationHost, url.path == provider.authorizationPath,
              url.port == nil, url.user == nil, url.password == nil, url.fragment == nil,
              let fields = url.queryItems, fields.count <= 16, Set(fields.map(\.name)).count == fields.count,
              fields.allSatisfy({ $0.value != nil }) else { return false }
        let query = Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.value!) })
        let callback = String(returnURL.absoluteString.dropLast("return".count)) + "callback"
        guard query["response_type"] == "code", query["redirect_uri"] == callback,
              query["state"] == id, query["code_challenge_method"] == "S256",
              let challenge = query["code_challenge"], challenge.utf8.count == 43,
              challenge.unicodeScalars.allSatisfy(unreserved.contains),
              query["login_hint"] == address, query["prompt"] == "consent",
              let clientID = query["client_id"], !clientID.isEmpty, clientID.utf8.count <= 512 else { return false }
        let scopes = Set((query["scope"] ?? "").split(separator: " ").map(String.init))
        let hintKeys: Set<String> = address == nil ? [] : ["login_hint"]
        switch provider {
        case .google:
            let expected = Set(["https://www.googleapis.com/auth/gmail.readonly"] + (sending ? ["https://www.googleapis.com/auth/gmail.send"] : []))
            return scopes == expected && query["access_type"] == "offline" && query["include_granted_scopes"] == "false" &&
                Set(query.keys) == Set(["response_type", "client_id", "redirect_uri", "scope", "access_type", "include_granted_scopes", "prompt", "state", "code_challenge_method", "code_challenge"]).union(hintKeys)
        case .microsoft:
            let prefix = "https://graph.microsoft.com/"
            let normalized = Set(scopes.map { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : $0 })
            return normalized == Set(["offline_access", "User.Read", "Mail.Read"] + (sending ? ["Mail.Send"] : [])) &&
                query["response_mode"] == "query" && Set(query.keys) == Set(["response_type", "response_mode", "client_id", "redirect_uri", "scope", "prompt", "state", "code_challenge_method", "code_challenge"]).union(hintKeys)
        }
    }
    func acceptsReturn(_ url: URL) -> Bool {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.queryItems?.count == 1, components.queryItems?.first?.name == "result",
              ["received", "denied"].contains(components.queryItems?.first?.value ?? "") else { return false }
        components.query = nil
        return components.url == returnURL
    }
}


struct MailboxReceiving: Decodable, Equatable, Sendable {
    struct Connection: Decodable, Equatable, Sendable {
        enum State: String, Decodable { case waiting, checked, attention }
        enum Method: String, Decodable { case imap, google, microsoft }
        enum ImportState: String, Decodable { case newMailOnly = "new_mail_only", importing, complete }
        let connectionID: String
        let address: String
        let state: State
        let detail: String?
        let method: Method
        let importState: ImportState
        enum CodingKeys: String, CodingKey {
            case connectionID = "connection_id", address, state, detail, method, importState = "import_state"
        }
    }
    struct Setup: Decodable, Equatable, Sendable {
        enum Method: String, Decodable { case imap, google, microsoft, unavailable }
        let address: String
        let host: String
        let username: String
        let port: UInt16
        let method: Method
        let instructions: String
        let helpURL: URL?
        let googleAvailable: Bool?
        let microsoftAvailable: Bool?
        var suggestedProvider: MailboxOAuthProvider? = nil
        enum CodingKeys: String, CodingKey {
            case address, host, username, port, method, instructions, helpURL = "help_url"
            case googleAvailable = "google_available", microsoftAvailable = "microsoft_available"
            case suggestedProvider = "suggested_provider"
        }
    }
    let canManage: Bool
    let connection: Connection?
    let setup: Setup?
    var authorization: MailboxAuthorization? = nil
    var googleAvailable: Bool? = nil
    var microsoftAvailable: Bool? = nil
    enum CodingKeys: String, CodingKey {
        case canManage = "can_manage", connection, setup, authorization
        case googleAvailable = "google_available", microsoftAvailable = "microsoft_available"
    }
    var isValid: Bool {
        guard canManage else { return false }
        if let connection {
            guard connection.connectionID.utf8.count == 64,
                  connection.connectionID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  newMessageEmailAddress(connection.address) == connection.address,
                  connection.detail.map({ $0.utf8.count <= 1024 }) ?? true,
                  connection.method == .imap || connection.importState == .newMailOnly else { return false }
        }
        if let setup {
            if setup.method == .google && setup.googleAvailable != true { return false }
            if setup.method == .microsoft && setup.microsoftAvailable != true { return false }
            guard newMessageEmailAddress(setup.address) == setup.address,
                  setup.host.utf8.count <= 253, setup.username.utf8.count <= 320, setup.port > 0,
                  setup.instructions.utf8.count <= 4096,
                  setup.helpURL.map({ $0.absoluteString == "https://support.apple.com/102525" }) ?? true
            else { return false }
        }
        return true
    }
}

struct MailboxImportInput: Encodable, Sendable {
    let coverage = "folders_except_junk"
    let address: String
    let host: String
    let username: String
    let password: String
    var port: UInt16 = 993
    var isValid: Bool {
        newMessageEmailAddress(address) != nil && !host.isEmpty && host.utf8.count <= 253 &&
            host.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46 }) &&
            !username.isEmpty && username.utf8.count <= 320 && !password.isEmpty && password.utf8.count <= 4096 && port > 0 &&
            !username.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) &&
            !password.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 })
    }
}

enum MailboxReceivingAction: Sendable {
    case load, prepare(String), connect(MailboxImportInput), check(String), disconnect(String)
    case authorize(MailboxOAuthProvider, address: String?, sending: Bool)
    case completeAuthorization(MailboxOAuthProvider, String)
    case cancelAuthorization(MailboxOAuthProvider, String)
}

struct MailboxReaderRoute: Hashable, Identifiable {
    let email: EmailLocator
    var exact = false
    var id: EmailLocator { email }
}

struct EmailLocator: Codable, Equatable, Hashable, Sendable {
    let mailbox: MailboxLocator
    let emailID: String
    let sequence: UInt64
    enum CodingKeys: String, CodingKey { case mailbox, emailID = "email_id", sequence }
}

struct Mailbox: Codable, Equatable, Sendable {
    let id: String
    let owner: MemberIdentity
    let createdAtMS: Int64
    enum CodingKeys: String, CodingKey { case id, owner, createdAtMS = "created_at_ms" }
    var locator: MailboxLocator { .init(accountID: owner.accountID, mailboxID: id) }
    var isValid: Bool {
        id == owner.memberID && ActivityPush.validReference(id) && id != "index" && ActivityPush.validReference(owner.accountID) &&
            createdAtMS > 0 && createdAtMS <= 253402300799999
    }
}

enum EmailDeliveryStatus: String, Codable, Hashable, Sendable {
    case unconfirmed, accepted, failed
    var text: String {
        switch self {
        case .accepted: localized("Sent")
        case .failed: localized("Email was not sent")
        case .unconfirmed: localized("Sending not confirmed. Check your sent mail before sending again.")
        }
    }
}

// The current folder remains owner-controlled.
enum EmailJunkClassification: String, Codable, Hashable, Sendable {
    case notEvaluated = "not_evaluated", unclassified
    case authenticationPolicyFailure = "authentication_policy_failure"
    case credentialRequest = "credential_request", advanceFee = "advance_fee"
    case deceptiveLink = "deceptive_link", credentialForm = "credential_form"
    case disguisedAttachment = "disguised_attachment"
}

struct EmailReception: Codable, Equatable, Hashable, Sendable {
    let envelopeFrom: String
    let recipient: String
    let claimedFrom: String
    let claimedTo: String
    let original: CanonicalReference
    let rawSHA256: String
    let brand: CanonicalReference?
    var junkClassification: EmailJunkClassification = .unclassified
    var sourceDateMS: Int64? = nil
    var claimedCc: String? = nil
    var claimedReplyTo: String? = nil
    var replyToAddresses: [String] = []
    enum CodingKeys: String, CodingKey {
        case envelopeFrom = "envelope_from", recipient, claimedFrom = "claimed_from", claimedTo = "claimed_to"
        case original, rawSHA256 = "raw_sha256", brand, sourceDateMS = "source_date_ms"
        case junkClassification = "junk_classification", claimedCc = "claimed_cc", claimedReplyTo = "claimed_reply_to", replyToAddresses = "reply_to_addresses"
    }
}

struct EmailDispatch: Codable, Equatable, Hashable, Sendable {
    let author: MemberIdentity
    let connectionID: String
    let sender: String
    let recipients: [String]
    let status: EmailDeliveryStatus
    var ccRecipients: [String] = []
    var bccRecipients: [String] = []
    var replyToAddresses: [String] = []
    enum CodingKeys: String, CodingKey {
        case author, connectionID = "connection_id", sender, recipients, status
        case ccRecipients = "cc_recipients", bccRecipients = "bcc_recipients", replyToAddresses = "reply_to_addresses"
    }
}

extension EmailDispatch {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        author = try fields.decode(MemberIdentity.self, forKey: .author)
        connectionID = try fields.decode(String.self, forKey: .connectionID)
        sender = try fields.decode(String.self, forKey: .sender)
        recipients = try fields.decode([String].self, forKey: .recipients)
        status = try fields.decode(EmailDeliveryStatus.self, forKey: .status)
        ccRecipients = try fields.decodeIfPresent([String].self, forKey: .ccRecipients) ?? []
        bccRecipients = try fields.decodeIfPresent([String].self, forKey: .bccRecipients) ?? []
        replyToAddresses = try fields.decodeIfPresent([String].self, forKey: .replyToAddresses) ?? []
    }
}


struct MailboxSourceAsset: Codable, Equatable, Hashable, Sendable {
    let id: String
    let sha256: String
    var isValid: Bool {
        ActivityPush.validReference(id) && id != "index" && Self.validDigest(sha256)
    }
    static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}


enum MailboxArchive: Codable, Equatable, Hashable, Sendable {
    case wholeAsset(MailboxSourceAsset), segmented(MailboxSourceAsset)
    private enum CodingKeys: String, CodingKey { case type, asset, manifest }
    private enum Kind: String, Codable { case wholeAsset = "whole_asset", segmented }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        switch try fields.decode(Kind.self, forKey: .type) {
        case .wholeAsset:
            guard !fields.contains(.manifest) else {
                throw DecodingError.dataCorruptedError(forKey: .manifest, in: fields, debugDescription: "Ambiguous archive representation")
            }
            self = .wholeAsset(try fields.decode(MailboxSourceAsset.self, forKey: .asset))
        case .segmented:
            guard !fields.contains(.asset) else {
                throw DecodingError.dataCorruptedError(forKey: .asset, in: fields, debugDescription: "Ambiguous archive representation")
            }
            self = .segmented(try fields.decode(MailboxSourceAsset.self, forKey: .manifest))
        }
    }
    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .wholeAsset(asset):
            try fields.encode(Kind.wholeAsset, forKey: .type)
            try fields.encode(asset, forKey: .asset)
        case let .segmented(manifest):
            try fields.encode(Kind.segmented, forKey: .type)
            try fields.encode(manifest, forKey: .manifest)
        }
    }
    var root: MailboxSourceAsset {
        switch self { case let .wholeAsset(value), let .segmented(value): value }
    }
    var isValid: Bool { root.isValid }
}


struct EmailHistorical: Codable, Equatable, Hashable, Sendable {
    enum Kind: String, Codable { case received, sent, draft, scheduled, mixed, unspecified }
    enum DateBasis: String, Codable { case sourceMetadata = "source_metadata", claimedHeader = "claimed_header" }
    let sourceNamespace: String
    let sourceRecordID: String
    let sourceSystem: String
    let sourcePosition: UInt64
    let sourceCount: UInt64
    let source: MailboxSourceAsset
    let original: MailboxSourceAsset
    let metadata: MailboxSourceAsset
    let catalog: MailboxSourceAsset
    let archive: MailboxArchive?
    let inputSHA256: String
    let kind: Kind
    let sourceDateMS: Int64?
    let dateBasis: DateBasis
    let claimedFrom: String
    let claimedTo: String
    let mappingNotes: String
    var claimedCc: String? = nil
    var claimedReplyTo: String? = nil
    var replyToAddresses: [String] = []
    enum CodingKeys: String, CodingKey {
        case sourceNamespace = "source_namespace", sourceRecordID = "source_record_id", sourceSystem = "source_system"
        case sourcePosition = "source_position", sourceCount = "source_count", source, original, metadata, catalog, archive
        case inputSHA256 = "input_sha256", kind, sourceDateMS = "source_date_ms", dateBasis = "date_basis"
        case claimedFrom = "claimed_from", claimedTo = "claimed_to", mappingNotes = "mapping_notes"
        case claimedCc = "claimed_cc", claimedReplyTo = "claimed_reply_to", replyToAddresses = "reply_to_addresses"
    }
    var presentation: String {
        switch kind {
        case .received: localized("Imported · Source received email")
        case .sent: localized("Imported · Source sent email")
        case .draft: localized("Imported · Source draft, not scheduled to send")
        case .scheduled: localized("Imported · Source schedule is inactive")
        case .mixed, .unspecified: localized("Imported email · Source status is not a Basstok delivery")
        }
    }
    var isValid: Bool {
        MailboxSourceAsset.validDigest(sourceNamespace) && MailboxSourceAsset.validDigest(inputSHA256) &&
            sourcePosition > 0 && sourcePosition <= sourceCount &&
            [source, original, metadata, catalog].allSatisfy(\.isValid) && (archive?.isValid ?? true) &&
            !sourceRecordID.isEmpty && validText(sourceRecordID, maximum: 512) &&
            !sourceSystem.isEmpty && validText(sourceSystem, maximum: 64) &&
            validText(claimedFrom, maximum: 8192) && validText(claimedTo, maximum: 8192) &&
            (claimedCc.map { validText($0, maximum: 8192) } ?? true) && (claimedReplyTo.map { validText($0, maximum: 8192) } ?? true) &&
            (claimedReplyTo != nil || replyToAddresses.isEmpty) && mailboxOptionalRecipients(replyToAddresses.joined(separator: ", ")) == replyToAddresses &&
            validText(mappingNotes, maximum: 1024) &&
            (sourceDateMS.map { (-62135596800000...253402300799999).contains($0) } ?? true)
    }
    private func validText(_ value: String, maximum: Int) -> Bool {
        value.utf8.count <= maximum && !value.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }
}

struct SavedEmailDraft: Codable, Equatable, Hashable, Sendable {
    enum State: Codable, Equatable, Hashable, Sendable {
        enum Kind: String, Codable { case editing, submitting, completed, discarded, scheduled }
        case editing, submitting(submissionID: String), completed(submissionID: String, sentEmail: MailboxEmailReply), discarded
        case scheduled(submissionID: String, batchID: String)
        private enum CodingKeys: String, CodingKey { case type, submissionID = "submission_id", sentEmail = "sent_email", batchID = "batch_id" }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            switch try fields.decode(Kind.self, forKey: .type) {
            case .editing: self = .editing
            case .submitting: self = .submitting(submissionID: try fields.decode(String.self, forKey: .submissionID))
            case .completed: self = .completed(submissionID: try fields.decode(String.self, forKey: .submissionID), sentEmail: try fields.decode(MailboxEmailReply.self, forKey: .sentEmail))
            case .discarded: self = .discarded
            case .scheduled: self = .scheduled(submissionID: try fields.decode(String.self, forKey: .submissionID), batchID: try fields.decode(String.self, forKey: .batchID))
            }
        }
        func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .editing: try fields.encode(Kind.editing, forKey: .type)
            case let .submitting(id): try fields.encode(Kind.submitting, forKey: .type); try fields.encode(id, forKey: .submissionID)
            case let .completed(id, sent): try fields.encode(Kind.completed, forKey: .type); try fields.encode(id, forKey: .submissionID); try fields.encode(sent, forKey: .sentEmail)
            case .discarded: try fields.encode(Kind.discarded, forKey: .type)
            case let .scheduled(id, batch): try fields.encode(Kind.scheduled, forKey: .type); try fields.encode(id, forKey: .submissionID); try fields.encode(batch, forKey: .batchID)
            }
        }
        var kind: Kind { switch self { case .editing: .editing; case .submitting: .submitting; case .completed: .completed; case .discarded: .discarded; case .scheduled: .scheduled } }
    }
    let creationID: String
    let creationSHA256: String
    let revision: UInt64
    let connectionID: String
    let recipient: String
    let replyTo: MailboxEmailReply?
    let state: State
    var cc = ""
    var bcc = ""
    var replyToAddresses = ""
    var stage: State.Kind { state.kind }
    enum CodingKeys: String, CodingKey {
        case creationID = "creation_id", creationSHA256 = "creation_sha256", revision, connectionID = "connection_id", recipient
        case replyTo = "reply_to", state, cc, bcc, replyToAddresses = "reply_to_addresses"
    }
}

struct MailboxDraftInput: Codable, Equatable, Sendable {
    var connectionID: String
    var recipient: String
    var subject: String
    var body: String
    var replyTo: MailboxEmailReply?
    var assetIDs: [String]
    var cc = ""
    var bcc = ""
    var replyToAddresses = ""
    enum CodingKeys: String, CodingKey {
        case connectionID = "connection_id", recipient, subject, body, replyTo = "reply_to", assetIDs = "asset_ids"
        case cc, bcc, replyToAddresses = "reply_to_addresses"
    }
}

struct MailboxDraftSubmission: Codable, Equatable, Sendable {
    let emailID: String
    let sequence: UInt64
    let revision: UInt64
    let creationID: String
    enum CodingKeys: String, CodingKey { case emailID = "email_id", sequence, revision, creationID = "creation_id" }
}

enum EmailDelivery: Codable, Equatable, Hashable, Sendable {
    case received(EmailReception), outgoing(EmailDispatch), historical(EmailHistorical), draft(SavedEmailDraft)
    private enum CodingKeys: String, CodingKey { case type }
    private enum Kind: String, Codable { case received, outgoing, historical, draft }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        switch try fields.decode(Kind.self, forKey: .type) {
        case .received: self = .received(try EmailReception(from: decoder))
        case .outgoing: self = .outgoing(try EmailDispatch(from: decoder))
        case .historical: self = .historical(try EmailHistorical(from: decoder))
        case .draft: self = .draft(try SavedEmailDraft(from: decoder))
        }
    }
    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .received(value):
            try fields.encode(Kind.received, forKey: .type); try value.encode(to: encoder)
        case let .outgoing(value):
            try fields.encode(Kind.outgoing, forKey: .type); try value.encode(to: encoder)
        case let .historical(value):
            try fields.encode(Kind.historical, forKey: .type); try value.encode(to: encoder)
        case let .draft(value):
            try fields.encode(Kind.draft, forKey: .type); try value.encode(to: encoder)
        }
    }
}

struct EmailOrganization: Codable, Equatable, Hashable, Sendable {
    let folder: EmailFolder
    let read: Bool
    let starred: Bool
    let labelIDs: [String]
    enum CodingKeys: String, CodingKey { case folder, read, starred, labelIDs = "label_ids" }
}

struct Email: Codable, Equatable, Hashable, Sendable, Identifiable {
    let id: String
    let mailboxID: String
    let sequence: UInt64
    let recordedAtMS: Int64
    let subject: String
    let body: String
    let delivery: EmailDelivery
    let organization: EmailOrganization
    let messageID: String?
    let references: [String]
    let assets: [CanonicalReference]
    enum CodingKeys: String, CodingKey {
        case id, mailboxID = "mailbox_id", sequence, recordedAtMS = "recorded_at_ms", subject, body, delivery
        case organization, messageID = "message_id", references, assets
    }
    var received: EmailReception? { if case let .received(value) = delivery { value } else { nil } }
    var outgoing: EmailDispatch? { if case let .outgoing(value) = delivery { value } else { nil } }
    var historical: EmailHistorical? { if case let .historical(value) = delivery { value } else { nil } }
    var savedDraft: SavedEmailDraft? { if case let .draft(value) = delivery { value } else { nil } }
    var sender: String { received?.claimedFrom ?? historical?.claimedFrom ?? outgoing?.sender ?? "" }
    var recipient: String { received?.claimedTo ?? historical?.claimedTo ?? outgoing?.recipients.joined(separator: ", ") ?? savedDraft?.recipient ?? "" }
    var recipientSummary: String {
        if let outgoing { return (outgoing.recipients + outgoing.ccRecipients + outgoing.bccRecipients).joined(separator: ", ") }
        if let savedDraft { return [savedDraft.recipient, savedDraft.cc, savedDraft.bcc].filter { !$0.isEmpty }.joined(separator: ", ") }
        return recipient
    }
    var recordedAt: Date { Date(timeIntervalSince1970: Double(recordedAtMS) / 1000) }
    var displayDate: Date { Date(timeIntervalSince1970: Double(received?.sourceDateMS ?? historical?.sourceDateMS ?? recordedAtMS) / 1000) }
    var preview: String {
        mailboxEmailPreview(body)
    }
    func locator(in mailbox: Mailbox) -> EmailLocator {
        .init(mailbox: mailbox.locator, emailID: id, sequence: sequence)
    }
    func isValid(in mailbox: Mailbox) -> Bool {
        guard mailbox.isValid, mailboxID == mailbox.id, ActivityPush.validReference(id), id != "index", sequence > 0,
              recordedAtMS > 0, recordedAtMS <= 253402300799999, subject.utf8.count <= 16384,
              body.utf8.count <= 10 * 1024 * 1024, references.count <= 64,
              Set(references).count == references.count, references.reduce(0, { $0 + $1.utf8.count }) <= 8192,
              references.allSatisfy(Self.validMessageID), messageID.map(Self.validMessageID) ?? true,
              assets.count <= 100, Set(assets.map(\.id)).count == assets.count,
              assets.allSatisfy({ ActivityPush.validReference($0.id) }),
              organization.labelIDs.count <= 16, Set(organization.labelIDs).count == organization.labelIDs.count,
              organization.labelIDs.allSatisfy(ActivityPush.validReference),
              !subject.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
              !body.unicodeScalars.contains(where: { $0.value == 127 || ($0.value < 32 && ![9, 10, 13].contains($0.value)) })
        else { return false }
        switch delivery {
        case let .received(value):
            return (value.envelopeFrom.isEmpty || newMessageEmailAddress(value.envelopeFrom) == value.envelopeFrom) &&
                newMessageEmailAddress(value.recipient) == value.recipient &&
                value.claimedFrom.utf8.count <= 8192 && value.claimedTo.utf8.count <= 8192 &&
                !value.claimedFrom.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) &&
                !value.claimedTo.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) &&
                (value.claimedCc.map { $0.utf8.count <= 8192 && !$0.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) } ?? true) &&
                (value.claimedReplyTo.map { $0.utf8.count <= 8192 && !$0.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) } ?? true) &&
                (value.claimedReplyTo != nil || value.replyToAddresses.isEmpty) &&
                mailboxOptionalRecipients(value.replyToAddresses.joined(separator: ", ")) == value.replyToAddresses &&
                ActivityPush.validReference(value.original.id) && !assets.contains(value.original) &&
                (value.sourceDateMS.map { (-62135596800000...253402300799999).contains($0) } ?? true) &&
                value.rawSHA256.utf8.count == 64 && value.rawSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) &&
                (value.brand.map { ActivityPush.validReference($0.id) && $0 != value.original && !assets.contains($0) } ?? true)
        case let .outgoing(value):
            return value.author == mailbox.owner && ActivityPush.validReference(value.connectionID) &&
                newMessageEmailAddress(value.sender) == value.sender && messageID != nil &&
                mailboxEnvelopeRecipients(to: value.recipients.joined(separator: ", "),
                    cc: value.ccRecipients.joined(separator: ", "), bcc: value.bccRecipients.joined(separator: ", ")) ==
                    value.recipients + value.ccRecipients + value.bccRecipients &&
                mailboxOptionalRecipients(value.replyToAddresses.joined(separator: ", ")) == value.replyToAddresses
        case let .historical(value):
            return value.isValid && !assets.contains(where: { asset in
                [value.source, value.original, value.metadata, value.catalog].contains(where: { $0.id == asset.id })
            }) && !(value.archive.map { archive in assets.contains(where: { $0.id == archive.root.id }) } ?? false)
        case let .draft(value):
            let lifecycle: Bool
            switch value.state {
            case .editing: lifecycle = organization.folder == .drafts
            case let .submitting(id): lifecycle = organization.folder == .drafts && UUID(uuidString: id)?.uuidString.lowercased() == id
            case let .scheduled(id, batch): lifecycle = organization.folder == .drafts && UUID(uuidString: id)?.uuidString.lowercased() == id && UUID(uuidString: batch)?.uuidString.lowercased() == batch
            case let .completed(submissionID, sent): lifecycle = organization.folder == .sent && UUID(uuidString: submissionID)?.uuidString.lowercased() == submissionID && sent.sequence > sequence && sent.emailID != id && ActivityPush.validReference(sent.emailID)
            case .discarded: lifecycle = organization.folder == .trash && body.isEmpty && subject.isEmpty && value.recipient.isEmpty && value.cc.isEmpty && value.bcc.isEmpty && value.replyToAddresses.isEmpty && assets.isEmpty && value.replyTo == nil
            }
            return lifecycle && UUID(uuidString: value.creationID)?.uuidString.lowercased() == value.creationID &&
                value.creationSHA256.utf8.count == 64 && value.creationSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) &&
                value.revision > 0 && value.revision < UInt64.max &&
                subject.utf8.count <= 512 && body.utf8.count <= 16384 && assets.count <= 4 &&
                [value.recipient, value.cc, value.bcc, value.replyToAddresses].allSatisfy({ field in
                    field.utf8.count <= 8192 && !field.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
                }) && organization.read && messageID == nil && references.isEmpty &&
                (value.replyTo.map { ActivityPush.validReference($0.emailID) && $0.sequence > 0 } ?? true)
        }
    }
    private static func validMessageID(_ value: String) -> Bool {
        (5...998).contains(value.utf8.count) && value.hasPrefix("<") && value.hasSuffix(">") && value.contains("@") &&
            value.dropFirst().dropLast().utf8.allSatisfy({ $0 > 32 && $0 < 127 && $0 != 60 && $0 != 62 })
    }
}

// Server-derived visible source recipients. No RFC header parsing in the client.
struct MailboxReplyTargets: Codable, Equatable, Hashable, Sendable {
    let to: [String]
    let cc: [String]
    var isValid: Bool {
        mailboxEnvelopeRecipients(to: to.joined(separator: ", "), cc: cc.joined(separator: ", "), bcc: "") == to + cc
    }
}

struct MailboxEmailPresentation: Codable, Equatable, Hashable, Sendable, Identifiable {
    let email: Email
    let threadID: String
    var replyAll: MailboxReplyTargets? = nil
    var id: String { email.id }
    enum CodingKeys: String, CodingKey { case email, threadID = "thread_id", replyAll = "reply_all" }
    func isValid(in mailbox: Mailbox) -> Bool {
        email.isValid(in: mailbox) && (replyAll?.isValid ?? true) && threadID.utf8.count == 64 &&
            threadID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    }
}

struct MailboxPage<Item: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    let items: [Item]
    let nextBefore: UInt64?
    enum CodingKeys: String, CodingKey { case items, nextBefore = "next_before" }
}

typealias MailboxEmailPage = MailboxPage<MailboxEmailPresentation>
typealias MailboxSummaryPage = MailboxPage<MailboxSummary>


struct MailboxSummary: Codable, Equatable, Sendable, Identifiable {
    struct Delivery: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case received, outgoing, historical, draft }
        let type: Kind
        var claimedFrom: String? = nil
        var claimedTo: String? = nil
        var sourceDateMS: Int64? = nil
        var brand: CanonicalReference? = nil
        var kind: EmailHistorical.Kind? = nil
        var sender: String? = nil
        var recipients: [String]? = nil
        var ccRecipients: [String]? = nil
        var bccRecipients: [String]? = nil
        var status: EmailDeliveryStatus? = nil
        var recipient: String? = nil
        var cc: String? = nil
        var bcc: String? = nil
        var revision: UInt64? = nil
        var state: SavedEmailDraft.State? = nil

        enum CodingKeys: String, CodingKey {
            case type, claimedFrom = "claimed_from", claimedTo = "claimed_to", sourceDateMS = "source_date_ms", brand, kind
            case sender, recipients, ccRecipients = "cc_recipients", bccRecipients = "bcc_recipients", status
            case recipient, cc, bcc, revision, state
        }

        var isValid: Bool {
            func claim(_ value: String?) -> Bool {
                value.map { $0.utf8.count <= 8192 && !$0.utf8.contains { $0 < 32 || $0 == 127 } } ?? false
            }
            switch type {
            case .received, .historical:
                let qualified = switch type {
                case .received: recipient.flatMap(newMessageEmailAddress).map { $0 == recipient } == true
                default: kind != nil && brand == nil
                }
                return qualified && claim(claimedFrom) && claim(claimedTo) &&
                    (sourceDateMS.map { (-62135596800000...253402300799999).contains($0) } ?? true) &&
                    (brand.map { ActivityPush.validReference($0.id) } ?? true)
            case .outgoing:
                guard let sender, newMessageEmailAddress(sender) == sender, status != nil,
                      let recipients, let ccRecipients, let bccRecipients else { return false }
                let addresses = recipients + ccRecipients + bccRecipients
                return !addresses.isEmpty && addresses.count <= 20 && addresses.allSatisfy { newMessageEmailAddress($0) == $0 }
            case .draft:
                guard let revision, revision > 0, let state, state.kind != .completed, state.kind != .discarded else { return false }
                return claim(recipient) && claim(cc) && claim(bcc)
            }
        }
    }

    let id: String
    let mailboxID: String
    let sequence: UInt64
    let recordedAtMS: Int64
    let subject: String
    let snippet: String
    let threadID: String
    var organization: EmailOrganization
    let hasAttachments: Bool
    let delivery: Delivery

    enum CodingKeys: String, CodingKey {
        case id, mailboxID = "mailbox_id", sequence, recordedAtMS = "recorded_at_ms", subject, snippet
        case threadID = "thread_id", organization, hasAttachments = "has_attachments", delivery
    }

    var isDraft: Bool { delivery.type == .draft }
    func locator(in mailbox: Mailbox) -> EmailLocator {
        .init(mailbox: mailbox.locator, emailID: id, sequence: sequence)
    }
    func isValid(in mailbox: Mailbox) -> Bool {
        mailboxID == mailbox.id && ActivityPush.validReference(id) && sequence > 0 &&
            (1...253402300799999).contains(recordedAtMS) && subject.utf8.count <= 16384 && snippet.utf8.count <= 243 &&
            threadID.utf8.count == 64 && threadID.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } &&
            organization.labelIDs.count <= 16 && Set(organization.labelIDs).count == organization.labelIDs.count &&
            organization.labelIDs.allSatisfy(ActivityPush.validReference) && delivery.isValid
    }
}

struct MailboxEmailQuery: Equatable, Sendable {
    var folder: EmailFolder? = .inbox
    var query = ""
    var read: Bool?
    var starred: Bool?
    var labelID: String?
    var threadID: String?
}

enum MailboxEmailChange: Sendable {
    case folder(EmailFolder), read(Bool), star(Bool), labels([String])
}

// One native deletion confirmation captures its exact owner, session and Emails.
struct MailboxDeletionSelection {
    let mailbox: Mailbox
    let emails: [EmailLocator]
    let scope: PersonalPresentation.Scope
    let authorizationID: UUID
    let accessRevision: UInt64

    @MainActor init?(mailbox: Mailbox, emails: [Email], state: AppState) {
        guard !emails.isEmpty, mailbox.owner == state.currentMemberIdentity,
              emails.allSatisfy({ $0.mailboxID == mailbox.id && $0.organization.folder == .trash && $0.savedDraft == nil }) else { return nil }
        self.mailbox = mailbox; self.emails = emails.map { $0.locator(in: mailbox) }
        scope = state.personalPresentationScope; authorizationID = state.sessionAuthorizationContextID
        accessRevision = state.personalPresentation.mailbox.mailboxAccessRevision
    }
    @MainActor init?(mailbox: Mailbox, summaries: [MailboxSummary], state: AppState) {
        guard !summaries.isEmpty, mailbox.owner == state.currentMemberIdentity,
              summaries.allSatisfy({ $0.mailboxID == mailbox.id && $0.organization.folder == .trash && !$0.isDraft }) else { return nil }
        self.mailbox = mailbox; self.emails = summaries.map { $0.locator(in: mailbox) }
        scope = state.personalPresentationScope; authorizationID = state.sessionAuthorizationContextID
        accessRevision = state.personalPresentation.mailbox.mailboxAccessRevision
    }
    @MainActor func isCurrent(in state: AppState) -> Bool {
        state.isAuthenticated && !state.accountPresentationUnavailable && mailbox.owner == state.currentMemberIdentity &&
            scope == state.personalPresentationScope && authorizationID == state.sessionAuthorizationContextID &&
            accessRevision == state.personalPresentation.mailbox.mailboxAccessRevision
    }
}

// Transient undo captures the exact owner
// and Email before the request; it never borrows a later screen's selection.
struct MailboxFolderMove: Equatable, Sendable {
    let mailbox: Mailbox
    let email: EmailLocator
    let previous: EmailFolder
    let destination: EmailFolder

    init?(mailbox: Mailbox, email: Email, destination: EmailFolder) {
        guard email.isValid(in: mailbox), email.savedDraft == nil,
              email.organization.folder != destination else { return nil }
        self.mailbox = mailbox
        self.email = email.locator(in: mailbox)
        previous = email.organization.folder
        self.destination = destination
    }

    init?(mailbox: Mailbox, summary: MailboxSummary, destination: EmailFolder) {
        guard summary.isValid(in: mailbox), !summary.isDraft, summary.organization.folder != destination else { return nil }
        self.mailbox = mailbox
        email = summary.locator(in: mailbox)
        previous = summary.organization.folder
        self.destination = destination
    }
}

struct MailboxEmailReply: Codable, Equatable, Hashable, Sendable {
    let emailID: String
    let sequence: UInt64
    enum CodingKeys: String, CodingKey { case emailID = "email_id", sequence }
}

struct MailboxEmailAttachment: Codable, Equatable, Sendable {
    let name: String
    let mediaType: String
    let data: Data
    enum CodingKeys: String, CodingKey { case name, mediaType = "media_type", data = "data_base64" }
}

struct MailboxSendInput: Codable, Equatable, Sendable {
    let connectionID: String
    let recipient: String
    let subject: String
    let body: String
    let bodyFormat: EmailBodyFormat
    let replyTo: MailboxEmailReply?
    var assetIDs: [String]
    var attachments: [MailboxEmailAttachment] = []
    var draft: MailboxDraftSubmission? = nil
    var cc = ""
    var bcc = ""
    var replyToAddresses = ""
    enum CodingKeys: String, CodingKey {
        case connectionID = "connection_id", recipient, subject, body, bodyFormat = "body_format"
        case replyTo = "reply_to", assetIDs = "asset_ids", attachments, draft
        case cc, bcc, replyToAddresses = "reply_to_addresses"
    }
    var recipientSummary: String { [recipient, cc, bcc].filter { !$0.isEmpty }.joined(separator: ", ") }
    var isValid: Bool {
        ActivityPush.validReference(connectionID) && mailboxEnvelopeRecipients(to: recipient, cc: cc, bcc: bcc) != nil &&
            mailboxOptionalRecipients(replyToAddresses) != nil &&
            subject.utf8.count <= 512 && body.utf8.count <= 16384 &&
            !subject.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) &&
            assetIDs.count + attachments.count <= 4 && Set(assetIDs).count == assetIDs.count &&
            assetIDs.allSatisfy(ActivityPush.validReference) &&
            (replyTo.map { ActivityPush.validReference($0.emailID) && $0.sequence > 0 } ?? true) &&
            attachments.reduce(0, { $0 + $1.data.count }) <= 8 * 1024 * 1024 &&
            attachments.allSatisfy {
                !$0.data.isEmpty && !$0.name.isEmpty && $0.name.utf8.count <= 255 &&
                    !$0.name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) &&
                    !$0.mediaType.isEmpty && $0.mediaType.utf8.count <= 128 &&
                    $0.mediaType.utf8.allSatisfy({ $0 > 32 && $0 < 127 })
            }
    }
}

extension MailboxSendInput {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        connectionID = try fields.decode(String.self, forKey: .connectionID)
        recipient = try fields.decode(String.self, forKey: .recipient)
        subject = try fields.decode(String.self, forKey: .subject)
        body = try fields.decode(String.self, forKey: .body)
        bodyFormat = try fields.decodeIfPresent(EmailBodyFormat.self, forKey: .bodyFormat) ?? .text
        replyTo = try fields.decodeIfPresent(MailboxEmailReply.self, forKey: .replyTo)
        assetIDs = try fields.decodeIfPresent([String].self, forKey: .assetIDs) ?? []
        attachments = try fields.decodeIfPresent([MailboxEmailAttachment].self, forKey: .attachments) ?? []
        draft = try fields.decodeIfPresent(MailboxDraftSubmission.self, forKey: .draft)
        cc = try fields.decodeIfPresent(String.self, forKey: .cc) ?? ""
        bcc = try fields.decodeIfPresent(String.self, forKey: .bcc) ?? ""
        replyToAddresses = try fields.decodeIfPresent(String.self, forKey: .replyToAddresses) ?? ""
        guard isValid else { throw BasstokTransportError.invalidResponse }
    }
}

struct MailboxEmailDraft {
    var recipient = ""
    var subject = ""
    var body = ""
    var replyTo: MailboxEmailReply?
    var attachments: [UploadAttachment] = []
    var forwardedAssets: [CanonicalReference] = []
    var savedReference: MailboxDraftSubmission? = nil
    var cc = ""
    var bcc = ""
    var replyToAddresses = ""
    private(set) var requestID = UUID().uuidString.lowercased()
    private(set) var submitted: MailboxSendInput?
    var hasText: Bool { !recipient.isEmpty || !cc.isEmpty || !bcc.isEmpty || !replyToAddresses.isEmpty ||
        !subject.isEmpty || !body.isEmpty || !attachments.isEmpty || !forwardedAssets.isEmpty }

    var hasValidAddressing: Bool {
        mailboxEnvelopeRecipients(to: recipient, cc: cc, bcc: bcc) != nil && mailboxOptionalRecipients(replyToAddresses) != nil
    }

    mutating func reply(to email: Email, all: MailboxReplyTargets? = nil) {
        replyTo = .init(emailID: email.id, sequence: email.sequence)
        let replies = email.received?.replyToAddresses ?? email.historical?.replyToAddresses ?? []
        recipient = email.outgoing?.recipients.joined(separator: ", ") ??
            (replies.isEmpty ? ((email.received?.claimedReplyTo ?? email.historical?.claimedReplyTo) == nil ? EmailAddressPresentation(email.sender).address : "") : replies.joined(separator: ", "))
        cc = ""
        if let all { recipient = all.to.joined(separator: ", "); cc = all.cc.joined(separator: ", ") }
        // Blind recipients never become visible reply recipients.
        bcc = ""
        subject = email.subject.isEmpty || email.subject.lowercased().hasPrefix("re:") ? email.subject : "Re: " + email.subject
    }

    static func forwarding(_ email: Email) -> Self {
        var visibleHeaders = [localized("Forwarded message"), localized("From: {0}", email.sender), localized("To: {0}", email.recipient)]
        let copies = email.outgoing?.ccRecipients.joined(separator: ", ") ?? email.received?.claimedCc ?? email.historical?.claimedCc ?? ""
        if !copies.isEmpty { visibleHeaders.append(localized("Cc: {0}", copies)) }
        visibleHeaders += [email.displayDate.formatted(date: .abbreviated, time: .shortened), localized("Subject: {0}", email.subject)]
        let headers = visibleHeaders.joined(separator: "\n")
        let quote = (headers + "\n\n" + email.body).components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
        return Self(subject: "Fwd: " + email.subject, body: "\n\n" + quote, forwardedAssets: email.assets)
    }

    mutating func prepare(connectionID: String) -> MailboxSendInput {
        if let submitted { return submitted }
        if let addresses = personalEmailRecipients(recipient) { recipient = addresses.joined(separator: ", ") }
        let input = MailboxSendInput(connectionID: connectionID, recipient: recipient, subject: subject,
            body: body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : body, bodyFormat: .markdown,
            replyTo: replyTo, assetIDs: forwardedAssets.map(\.id),
            cc: mailboxOptionalRecipients(cc)?.joined(separator: ", ") ?? cc,
            bcc: mailboxOptionalRecipients(bcc)?.joined(separator: ", ") ?? bcc,
            replyToAddresses: mailboxOptionalRecipients(replyToAddresses)?.joined(separator: ", ") ?? replyToAddresses)
        submitted = input
        return input
    }

    mutating func rejected() { submitted = nil; requestID = UUID().uuidString.lowercased() }
}

struct PendingMailboxEmail: Identifiable {
    enum Status: Equatable { case waiting, sending, needsCheck, rejected, sent(MailboxEmailPresentation) }
    let id: String
    let mailbox: Mailbox
    let input: MailboxSendInput
    let from: String
    let createdAt: Date
    var undoUntil: Date
    var attachments: [UploadAttachment] = []
    var status: Status = .waiting
    var destination: EmailLocator?
    var submitted: MailboxSendInput?
    var scheduleAt: Date?
    var canCheckResult: Bool { submitted != nil && scheduleAt != nil }
    var isFinished: Bool { if case .sent = status { true } else { false } }
    var editableDraft: MailboxEmailDraft {
        let prepared = submitted ?? input
        let inline = prepared.attachments.map { UploadAttachment(id: UUID().uuidString.lowercased(), name: $0.name, mediaType: $0.mediaType, data: $0.data) }
        return MailboxEmailDraft(recipient: prepared.recipient, subject: prepared.subject, body: prepared.body,
            replyTo: prepared.replyTo, attachments: submitted == nil ? attachments : inline,
            forwardedAssets: prepared.assetIDs.map { CanonicalReference(id: $0) }, savedReference: status == .rejected ? nil : prepared.draft,
            cc: prepared.cc, bcc: prepared.bcc, replyToAddresses: prepared.replyToAddresses)
    }
}

// Derived view values only;
// the accessibility key never becomes an Email identity or authorizes an action.
// Strict single presentation address. Display names never select records;
// unsupported or multi-address claims fall back rather than guessing.
func canonicalEmailPhotoAddress(_ raw: String) -> String? {
    guard !raw.utf8.contains(where: { $0 < 32 || $0 == 127 }), raw.utf8.count <= 8192 else { return nil }
    let value = raw.trimmingCharacters(in: .whitespaces)
    let parsed: String
    if let opening = value.firstIndex(of: "<"), value.hasSuffix(">") {
        let name = value[..<opening]
        guard !name.contains(">"), !name.contains(","), !name.contains("@"),
              !value[value.index(after: opening)..<value.index(before: value.endIndex)].contains("<") else { return nil }
        parsed = String(value[value.index(after: opening)..<value.index(before: value.endIndex)])
    } else { parsed = value }
    guard let address = newMessageEmailAddress(parsed), address == parsed,
          let separator = address.firstIndex(of: "@") else { return nil }
    return String(address[...separator]) + address[address.index(after: separator)...].lowercased()
}

struct MailboxEmailDisplay {
    let accessibilityKey: String
    let folder: EmailFolder
    let sender: String
    let recipient: String
    let recipientSummary: String
    let cc: String?
    let bcc: String
    let replyToAddresses: [String]
    let unusableReplyTo: Bool
    let date: Date
    let subject: String
    let body: String
    let bodyFormat: EmailBodyFormat
    let showsRecipient: Bool
    let brandAssetID: String?
    let contactPhotoAddress: String?
    private let listSnippet: String?

    init(email: Email) {
        listSnippet = nil
        accessibilityKey = email.id
        folder = email.organization.folder
        sender = email.sender; recipient = email.recipient; recipientSummary = email.recipientSummary
        if let outgoing = email.outgoing {
            cc = outgoing.ccRecipients.isEmpty ? nil : outgoing.ccRecipients.joined(separator: ", ")
        } else { cc = email.received?.claimedCc ?? email.historical?.claimedCc }
        bcc = email.outgoing?.bccRecipients.joined(separator: ", ") ?? ""
        replyToAddresses = email.outgoing?.replyToAddresses ?? email.received?.replyToAddresses ?? email.historical?.replyToAddresses ?? []
        unusableReplyTo = (email.received?.claimedReplyTo ?? email.historical?.claimedReplyTo) != nil && replyToAddresses.isEmpty
        date = email.displayDate; subject = email.subject; body = email.body; bodyFormat = .markdown
        showsRecipient = email.outgoing != nil || email.historical?.kind == .sent || email.savedDraft != nil
        brandAssetID = email.received?.brand?.id
        if email.savedDraft != nil { contactPhotoAddress = nil }
        else if let historical = email.historical, ![.received, .sent].contains(historical.kind) { contactPhotoAddress = nil }
        else if showsRecipient {
            contactPhotoAddress = canonicalEmailPhotoAddress(recipientSummary)
        } else { contactPhotoAddress = canonicalEmailPhotoAddress(sender) }
    }

    init(summary: MailboxSummary) {
        let delivery = summary.delivery
        accessibilityKey = summary.id; folder = summary.organization.folder
        sender = delivery.claimedFrom ?? delivery.sender ?? ""
        recipient = delivery.claimedTo ?? delivery.recipients?.joined(separator: ", ") ?? delivery.recipient ?? ""
        cc = delivery.cc ?? delivery.ccRecipients?.joined(separator: ", ")
        bcc = delivery.bcc ?? delivery.bccRecipients?.joined(separator: ", ") ?? ""
        recipientSummary = [recipient, cc ?? "", bcc].filter { !$0.isEmpty }.joined(separator: ", ")
        replyToAddresses = []; unusableReplyTo = false
        date = Date(timeIntervalSince1970: Double(delivery.sourceDateMS ?? summary.recordedAtMS) / 1000)
        subject = summary.subject; body = ""; bodyFormat = .text
        listSnippet = summary.snippet
        showsRecipient = delivery.type == .outgoing || delivery.kind == .sent || summary.isDraft
        brandAssetID = delivery.brand?.id
        if summary.isDraft || (delivery.type == .historical && delivery.kind != .received && delivery.kind != .sent) {
            contactPhotoAddress = nil
        } else {
            contactPhotoAddress = canonicalEmailPhotoAddress(showsRecipient ? recipientSummary : sender)
        }
    }

    init(pending: PendingMailboxEmail) {
        listSnippet = nil
        accessibilityKey = "pending-" + pending.id
        folder = .sent
        let input = pending.input
        sender = pending.from; recipient = input.recipient; recipientSummary = input.recipientSummary
        cc = input.cc.isEmpty ? nil : input.cc; bcc = input.bcc
        replyToAddresses = mailboxOptionalRecipients(input.replyToAddresses) ?? []
        unusableReplyTo = false
        date = pending.createdAt; subject = input.subject; body = input.body; bodyFormat = input.bodyFormat
        showsRecipient = true; brandAssetID = nil
        contactPhotoAddress = canonicalEmailPhotoAddress(recipientSummary)
    }

    var counterpart: String {
        let address = EmailAddressPresentation(sender)
        return showsRecipient ? recipientSummary : address.name ?? address.address
    }
    var recipientLine: String {
        if !recipient.isEmpty { return localized("To: {0}", recipient) }
        if let cc, !cc.isEmpty { return localized("Cc: {0}", cc) }
        if !bcc.isEmpty { return localized("Bcc: {0}", bcc) }
        return localized("Addresses")
    }
    var heading: String { subject.isEmpty ? localized("No subject") : subject }
    var preview: String { listSnippet ?? mailboxEmailPreview(body) }
}

private func mailboxEmailPreview(_ body: String) -> String {

    // A bounded snippet must not parse/copy an entire multi-megabyte imported Email.
    let snippet = String(decoding: body.utf8.prefix(4096), as: UTF8.self)
    return String(memberMarkdown(snippet, baseURL: nil).characters.prefix(512))
}

// Reuse the same typed plain-address parser
// for each role; only the combined envelope consumes delivery allowance.
func mailboxOptionalRecipients(_ input: String) -> [String]? {
    input.isEmpty ? [] : personalEmailRecipients(input)
}

func mailboxEnvelopeRecipients(to: String, cc: String, bcc: String) -> [String]? {
    guard let to = mailboxOptionalRecipients(to), let cc = mailboxOptionalRecipients(cc),
          let bcc = mailboxOptionalRecipients(bcc) else { return nil }
    let values = to + cc + bcc
    return (1...20).contains(values.count) && Set(values).count == values.count ? values : nil
}

extension SavedEmailDraft {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        creationID = try fields.decode(String.self, forKey: .creationID)
        creationSHA256 = try fields.decode(String.self, forKey: .creationSHA256)
        revision = try fields.decode(UInt64.self, forKey: .revision)
        connectionID = try fields.decode(String.self, forKey: .connectionID)
        recipient = try fields.decode(String.self, forKey: .recipient)
        replyTo = try fields.decodeIfPresent(MailboxEmailReply.self, forKey: .replyTo)
        state = try fields.decode(State.self, forKey: .state)
        cc = try fields.decodeIfPresent(String.self, forKey: .cc) ?? ""
        bcc = try fields.decodeIfPresent(String.self, forKey: .bcc) ?? ""
        replyToAddresses = try fields.decodeIfPresent(String.self, forKey: .replyToAddresses) ?? ""
    }
}

extension EmailReception {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        envelopeFrom = try fields.decode(String.self, forKey: .envelopeFrom)
        recipient = try fields.decode(String.self, forKey: .recipient)
        claimedFrom = try fields.decode(String.self, forKey: .claimedFrom)
        claimedTo = try fields.decode(String.self, forKey: .claimedTo)
        original = try fields.decode(CanonicalReference.self, forKey: .original)
        rawSHA256 = try fields.decode(String.self, forKey: .rawSHA256)
        brand = try fields.decodeIfPresent(CanonicalReference.self, forKey: .brand)
        junkClassification = try fields.decode(EmailJunkClassification.self, forKey: .junkClassification)
        sourceDateMS = try fields.decodeIfPresent(Int64.self, forKey: .sourceDateMS)
        claimedCc = try fields.decodeIfPresent(String.self, forKey: .claimedCc)
        claimedReplyTo = try fields.decodeIfPresent(String.self, forKey: .claimedReplyTo)
        replyToAddresses = try fields.decodeIfPresent([String].self, forKey: .replyToAddresses) ?? []
    }
}

extension EmailHistorical {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        sourceNamespace = try fields.decode(String.self, forKey: .sourceNamespace)
        sourceRecordID = try fields.decode(String.self, forKey: .sourceRecordID)
        sourceSystem = try fields.decode(String.self, forKey: .sourceSystem)
        sourcePosition = try fields.decode(UInt64.self, forKey: .sourcePosition)
        sourceCount = try fields.decode(UInt64.self, forKey: .sourceCount)
        source = try fields.decode(MailboxSourceAsset.self, forKey: .source)
        original = try fields.decode(MailboxSourceAsset.self, forKey: .original)
        metadata = try fields.decode(MailboxSourceAsset.self, forKey: .metadata)
        catalog = try fields.decode(MailboxSourceAsset.self, forKey: .catalog)
        archive = try fields.decodeIfPresent(MailboxArchive.self, forKey: .archive)
        inputSHA256 = try fields.decode(String.self, forKey: .inputSHA256)
        kind = try fields.decode(Kind.self, forKey: .kind)
        sourceDateMS = try fields.decodeIfPresent(Int64.self, forKey: .sourceDateMS)
        dateBasis = try fields.decode(DateBasis.self, forKey: .dateBasis)
        claimedFrom = try fields.decode(String.self, forKey: .claimedFrom)
        claimedTo = try fields.decode(String.self, forKey: .claimedTo)
        mappingNotes = try fields.decode(String.self, forKey: .mappingNotes)
        claimedCc = try fields.decodeIfPresent(String.self, forKey: .claimedCc)
        claimedReplyTo = try fields.decodeIfPresent(String.self, forKey: .claimedReplyTo)
        replyToAddresses = try fields.decodeIfPresent([String].self, forKey: .replyToAddresses) ?? []
    }
}

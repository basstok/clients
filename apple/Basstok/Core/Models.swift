import Foundation
import Network

enum CommunityAddress {
    static func hostname(_ input: String) -> String? {
        let label = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard label.range(of: "^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$", options: .regularExpression) != nil else { return nil }
        return label + ".basstok.com"
    }
}

// The in-app browser sign-in scanner accepts one closed command.
struct BrowserSignInCommand: Sendable, Equatable {
    let origin: URL
    let code: String

    enum Failure: Error {
        case invalidCode, accountUnavailable
    }

    private init(origin: URL, code: String) {
        self.origin = origin
        self.code = code
    }

    static func parse(_ text: String) throws -> Self {
        guard text.utf8.count <= 2048, text.hasPrefix("basstok://browser-sign-in?"),
              let components = URLComponents(string: text), components.percentEncodedFragment == nil,
              let items = components.queryItems, items.count == 2,
              let address = items.first(where: { $0.name == "origin" })?.value,
              let code = items.first(where: { $0.name == "code" })?.value,
              code.utf8.count == 64,
              code.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let origin = exactHTTPSOrigin(address) else { throw Failure.invalidCode }
        return Self(origin: origin, code: code)
    }

    static func exactHTTPSOrigin(_ address: String) -> URL? {
        guard address.utf8.count <= 2048, address.hasPrefix("https://"),
              address.utf8.allSatisfy({ (33...126).contains($0) }),
              let origin = try? BasstokAPI.normalizeCommunityAddress(address, allowLocalHTTP: false),
              origin.absoluteString == address else { return nil }
        return origin
    }
}

struct BrowserSignInInspection: Decodable, Sendable {
    let destinationOrigin: String
    let accountName: String

    enum CodingKeys: String, CodingKey {
        case destinationOrigin = "destination_origin"
        case accountName = "account_name"
    }
}


// The QR selects a one-time review without conveying OAuth credentials.
struct ApplicationApprovalCommand: Equatable, Sendable {
    let origin: URL
    let userCode: String

    enum Failure: Error { case invalidCode, differentAccount }

    private init(origin: URL, userCode: String) {
        self.origin = origin
        self.userCode = userCode
    }

    static func parse(_ text: String) throws -> Self {
        let marker = "/oauth/device?user_code="
        guard text.utf8.count <= 2048, let separator = text.range(of: marker),
              let origin = BrowserSignInCommand.exactHTTPSOrigin(String(text[..<separator.lowerBound]))
        else { throw Failure.invalidCode }
        let code = text[separator.upperBound...]
        guard (22...256).contains(code.utf8.count),
              code.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || $0 == 45 || $0 == 95 }) else {
            throw Failure.invalidCode
        }
        return Self(origin: origin, userCode: String(code))
    }
}

struct ApplicationApprovalInspection: Decodable, Sendable {
    let accountID: String
    let accountName: String
    let applicationID: String
    let applicationName: String
    let labelID: String
    let labelName: String
    let createTopics: Bool?

    private enum CodingKeys: String, CodingKey {
        case accountID = "account_id", accountName = "account_name"
        case applicationID = "application_id", applicationName = "application_name"
        case labelID = "label_id", labelName = "label_name"
        case createTopics = "create_topics"
    }

    var hasValidReview: Bool {
        [accountID, accountName, applicationID, applicationName, labelID, labelName].allSatisfy {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                $0.utf8.count <= 1024 && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }
    }
}

struct ApplicationGrant: Decodable, Identifiable, Sendable {
    let id: String
    let applicationID: String
    let applicationName: String
    let scopes: [String]
    let contentLabelIDs: [String]
    let createdAt: String

    private enum CodingKeys: String, CodingKey {
        case id, scopes
        case applicationID = "application_id", applicationName = "application_name"
        case contentLabelIDs = "content_label_ids", createdAt = "created_at"
    }
}

struct ApplicationGrantPage: Decodable, Sendable {
    let items: [ApplicationGrant]
    let nextOffset: UInt64?

    private enum CodingKeys: String, CodingKey {
        case items
        case nextOffset = "next_offset"
    }
}

struct AccountContact: Codable, Identifiable, Hashable, Sendable {
    var id: String
    let name: String
    let numbers: [String]
    let emails: [String]

    enum CodingKeys: String, CodingKey {
        case id, name
        case numbers = "phone_numbers"
        case emails = "email_addresses"
    }

    var recipients: [String] { numbers + emails }

    var basstokAddresses: [String] { emails.compactMap { BasstokContactAddress($0)?.address } }

    var alphabeticalSection: String {
        let initial = String(name.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en"))
            .prefix(1)).uppercased()
        return initial.range(of: "^[A-Z]$", options: .regularExpression) != nil ? initial : "#"
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || name.localizedStandardContains(query) ||
            recipients.contains { $0.localizedStandardContains(query) } ||
            pickedPhoneNumber(query).map { number in numbers.contains { $0.contains(number) } } == true
    }
}

struct MemberContacts: Codable, Equatable, Sendable {
    struct Source: Codable, Equatable, Sendable {
        let id: String
        let contacts: [AccountContact]
    }
    let revision: UInt64
    let sources: [Source]

    var isValid: Bool {
        guard sources.count <= 4, sources.isEmpty || revision > 0,
              Set(sources.map(\.id)).count == sources.count else { return false }
        return sources.allSatisfy { source in
            guard UUID(uuidString: source.id)?.uuidString.lowercased() == source.id,
                  source.contacts.count <= 2000, Set(source.contacts.map(\.id)).count == source.contacts.count else { return false }
            var bytes = 0
            return source.contacts.allSatisfy { contact in
                bytes += ([contact.id, contact.name] + contact.recipients).reduce(0) { $0 + $1.utf8.count }
                return bytes <= 512 * 1024 && contact.id.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil &&
                    !contact.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && contact.name.utf8.count <= 512 &&
                    !contact.name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) &&
                    !contact.recipients.isEmpty && contact.numbers.count <= 16 && contact.emails.count <= 16 &&
                    Set(contact.numbers).count == contact.numbers.count && Set(contact.emails).count == contact.emails.count &&
                    contact.numbers.allSatisfy { $0.utf8.count <= 32 && $0.range(of: "^\\+?[0-9]+$", options: .regularExpression) != nil } &&
                    contact.emails.allSatisfy { address in
                        guard address.utf8.count <= 254, newMessageEmailAddress(address) == address,
                              let domain = address.split(separator: "@").last else { return false }
                        return domain == domain.lowercased()
                    }
            }
        }
    }

    func combined(with local: [AccountContact]) -> [AccountContact] {
        var seen = Set<AccountContact>()
        let stored = sources.flatMap { source in source.contacts.map { contact in
            var entry = contact
            entry.id = source.id + "/" + contact.id
            return entry
        } }
        return (stored + local).compactMap { contact -> AccountContact? in
            var presentation = contact
            presentation.id = ""
            guard seen.insert(presentation).inserted else { return nil }
            return contact
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

struct DeviceContactSource: Codable, Equatable, Sendable {
    let sourceID: String
    var readAllowed: Bool
}

struct ContactsSnapshot: Sendable {
    let contacts: [AccountContact]
    let truncated: Bool
    let syncFailed: Bool
}




struct DNSAddress: Codable, Equatable, Sendable { var address: String }
struct DNSTarget: Codable, Equatable, Sendable { var target: String }
struct DNSMX: Codable, Equatable, Sendable { var preference: UInt16; var exchange: String }
struct DNSTXT: Codable, Equatable, Sendable { var strings: [String] }
struct DNSCAA: Codable, Equatable, Sendable { var flags: UInt8; var tag: String; var value: String }
struct DNSSOA: Codable, Equatable, Sendable {
    var primary: String
    var mailbox: String
    var serial: UInt32
    var refresh: UInt32
    var retry: UInt32
    var expire: UInt32
    var minimum: UInt32
}

enum DNSRecordData: Codable, Equatable, Sendable {
    case a(DNSAddress)
    case aaaa(DNSAddress)
    case cname(DNSTarget)
    case mx(DNSMX)
    case txt(DNSTXT)
    case caa(DNSCAA)
    case ns(DNSTarget)
    case soa(DNSSOA)
    private enum CodingKeys: String, CodingKey { case type }
    var type: String {
        switch self {
        case .a: return "A"
        case .aaaa: return "AAAA"
        case .cname: return "CNAME"
        case .mx: return "MX"
        case .txt: return "TXT"
        case .caa: return "CAA"
        case .ns: return "NS"
        case .soa: return "SOA"
        }
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .type) {
        case "A": self = .a(try DNSAddress(from: decoder))
        case "AAAA": self = .aaaa(try DNSAddress(from: decoder))
        case "CNAME": self = .cname(try DNSTarget(from: decoder))
        case "MX": self = .mx(try DNSMX(from: decoder))
        case "TXT": self = .txt(try DNSTXT(from: decoder))
        case "CAA": self = .caa(try DNSCAA(from: decoder))
        case "NS": self = .ns(try DNSTarget(from: decoder))
        case "SOA": self = .soa(try DNSSOA(from: decoder))
        default: throw DecodingError.dataCorruptedError(forKey: .type, in: values, debugDescription: "Unknown DNS type")
        }
    }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(type, forKey: .type)
        switch self {
        case .a(let value): try value.encode(to: encoder)
        case .aaaa(let value): try value.encode(to: encoder)
        case .cname(let value): try value.encode(to: encoder)
        case .mx(let value): try value.encode(to: encoder)
        case .txt(let value): try value.encode(to: encoder)
        case .caa(let value): try value.encode(to: encoder)
        case .ns(let value): try value.encode(to: encoder)
        case .soa(let value): try value.encode(to: encoder)
        }
    }
    var displayValues: [String] {
        switch self {
        case .a(let value), .aaaa(let value): return [value.address]
        case .cname(let value), .ns(let value): return [value.target]
        case .mx(let value): return [value.exchange]
        case .txt(let value): return value.strings
        case .caa(let value): return [value.tag, value.value]
        case .soa(let value): return [value.primary, value.mailbox]
        }
    }
}

struct DNSRecord: Codable, Equatable, Sendable {
    var owner: String
    var ttl: UInt32
    var data: DNSRecordData
}
struct DNSClaim: Codable, Identifiable, Equatable, Sendable {
    enum State: String, Codable, Sendable { case pending, verified, prepared, published }
    let id: String
    let apex: String
    let generation: UInt64
    let state: State
    let verificationRecord: String
    let verificationValue: String
    enum CodingKeys: String, CodingKey {
        case id, apex, generation, state
        case verificationRecord = "verification_record", verificationValue = "verification_value"
    }
}
struct CloudflareAuthorization: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable { case awaitingProvider = "awaiting_provider", ready, exchanging }
    let id: String
    let state: State
    let expires_at: UInt64

    var isReady: Bool { state == .ready && Double(expires_at) > Date().timeIntervalSince1970 }
    static func validID(_ value: String) -> Bool {
        value.utf8.count == 43 && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }
}


enum NativeDNSHandoff: String, Codable, Sendable {
    case notActive = "not_active", cleanupRequired = "cleanup_required", complete
}
struct CloudflareConnection: Codable, Equatable, Sendable {
    let available: Bool
    let connected: Bool
    let revocation_pending: Bool
    let authorization: CloudflareAuthorization?
    var certificate_validation_pending: Bool = false
    var native_dns: NativeDNSHandoff = .notActive

    var nativeDNSActive: Bool { native_dns != .notActive }

    func validated() throws -> Self {
        guard !(connected && revocation_pending),
              !(revocation_pending && authorization != nil),
              !(nativeDNSActive && certificate_validation_pending),
              !(native_dns == .complete && (connected || revocation_pending || authorization != nil)),
              authorization.map({ CloudflareAuthorization.validID($0.id) && $0.expires_at > 0 }) ?? true
        else { throw BasstokTransportError.invalidResponse }
        return self
    }
}

struct CloudflareCAAData: Codable, Equatable, Sendable {
    let flags: UInt8
    let tag: String
    let value: String
}

struct CloudflareDNSRecord: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let type: String
    let content: String
    let ttl: UInt32
    let proxied: Bool?
    let priority: UInt16?
    var data: CloudflareCAAData? = nil

    var input: CloudflareDNSRecordInput {
        CloudflareDNSRecordInput(name: name, type: type, content: content, ttl: ttl, proxied: proxied, priority: priority, data: data)
    }
}

struct CloudflareDNSRecordInput: Codable, Equatable, Sendable {
    let name: String
    let type: String
    let content: String
    let ttl: UInt32
    let proxied: Bool?
    let priority: UInt16?
    var data: CloudflareCAAData? = nil

    func record(id: String) -> CloudflareDNSRecord {
        CloudflareDNSRecord(id: id, name: name, type: type, content: content, ttl: ttl, proxied: proxied, priority: priority, data: data)
    }

    func valid(apex: String) -> Bool {
        name.utf8.count <= 253 && DNSRecord.validName(name) && (name == apex || name.hasSuffix("." + apex)) &&
        ["A", "AAAA", "CNAME", "MX", "TXT", "CAA", "NS"].contains(type) &&
        !content.isEmpty && content.utf8.count <= 4096 && content.utf8.allSatisfy { $0 >= 32 && $0 <= 126 } &&
        (ttl == 1 || (30...86400).contains(ttl)) && (type == "MX") == (priority != nil) &&
        (type == "CAA") == (data != nil) &&
        (data.map { data in
            !data.tag.isEmpty && data.tag.utf8.count <= 255 &&
            data.tag.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) } &&
            data.value.utf8.count <= 4096 && data.value.utf8.allSatisfy { $0 >= 32 && $0 <= 126 }
        } ?? true) && (["A", "AAAA", "CNAME"].contains(type) ? proxied != nil : proxied != true)
    }
}


struct CloudflareDNSCreation: Codable, Sendable {
    let id: String
    let record: CloudflareDNSRecordInput
}


struct CloudflareDNSAssignment: Codable, Identifiable, Sendable {
    let id: String
    let record: CloudflareDNSRecord
    let matches: Bool
    var revision: UInt64 = 1
    var pending_update: CloudflareDNSUpdate? = nil
}

enum CloudflareDNSUpdateOperation: String, Codable, Sendable { case update, delete }

struct CloudflareDNSUpdate: Codable, Sendable {
    let id: String
    let record: CloudflareDNSRecord
    var operation: CloudflareDNSUpdateOperation = .update
}

struct CloudflareDNSInspection: Codable, Sendable {
    let claim_id: String
    let generation: UInt64
    let records: [CloudflareDNSRecord]
    var assignments: [CloudflareDNSAssignment] = []
    var pending_creation: CloudflareDNSCreation? = nil
    var certificate_validation_pending: Bool = false

    func validated(for claim: DNSClaim) throws -> Self {
        guard claim_id == claim.id, generation == claim.generation, generation > 0,
              records.count <= 100, Set(records.map(\.id)).count == records.count,
              assignments.count <= 100, Set(assignments.map(\.id)).count == assignments.count,
              Set(assignments.map(\.record.id)).count == assignments.count,
              assignments.filter({ $0.pending_update != nil }).count + (pending_creation == nil ? 0 : 1) <= 1,
              !certificate_validation_pending || (pending_creation == nil && assignments.allSatisfy { $0.pending_update == nil }),
              (pending_creation.map { creation in
                  creation.id.utf8.count == 64 && creation.id.utf8.allSatisfy { "0123456789abcdef".utf8.contains($0) } &&
                  assignments.count < 100 && !assignments.contains { $0.id == creation.id } &&
                  creation.record.valid(apex: claim.apex) && !(creation.record.type == "NS" && creation.record.name == claim.apex)
              } ?? true),
              assignments.allSatisfy({ assigned in
                  assigned.id.utf8.count == 64 && assigned.id.utf8.allSatisfy { "0123456789abcdef".utf8.contains($0) } &&
                  assigned.revision > 0 &&
                  (assigned.pending_update.map { pending in
                      pending.id.utf8.count == 64 && pending.id.utf8.allSatisfy { "0123456789abcdef".utf8.contains($0) } &&
                      !assignments.contains(where: { $0.id == pending.id }) &&
                      pending.record.id == assigned.record.id && pending.record.name == assigned.record.name &&
                      pending.record.type == assigned.record.type &&
                      (pending.operation == .delete
                          ? pending.record == assigned.record && !(pending.record.type == "NS" && pending.record.name == claim.apex)
                          : assigned.revision < UInt64.max && pending.record != assigned.record)
                  } ?? true) &&
                  (!assigned.matches || records.contains(assigned.record))
              }),
              (records + assignments.map(\.record) + assignments.compactMap(\.pending_update?.record)).allSatisfy({ record in
                  record.id.utf8.count == 32 && record.id.utf8.allSatisfy { "0123456789abcdef".utf8.contains($0) } &&
                  record.input.valid(apex: claim.apex)
              }) else { throw BasstokTransportError.invalidResponse }
        return self
    }
}

struct CloudflareRecordDraft {
    let originalProxy: Bool?
    var name: String
    var type: String
    var content: String
    var ttl: String
    var priority: String
    var proxied: Bool
    var flags: String
    var tag: String
    var value: String

    init(_ record: CloudflareDNSRecord) {
        originalProxy = record.proxied
        name = record.name; type = record.type; content = record.content; ttl = String(record.ttl)
        priority = String(record.priority ?? 0); proxied = record.proxied == true
        flags = String(record.data?.flags ?? 0); tag = record.data?.tag ?? ""; value = record.data?.value ?? ""
    }

    init(apex: String) {
        originalProxy = nil
        name = apex; type = "TXT"; content = ""; ttl = "1"; priority = "0"
        proxied = false; flags = "0"; tag = "issue"; value = ""
    }

    func input() throws -> CloudflareDNSRecordInput {
        guard let seconds = UInt32(ttl), seconds == 1 || (30...86400).contains(seconds),
              type != "MX" || UInt16(priority) != nil,
              type != "CAA" || UInt8(flags) != nil else { throw BasstokTransportError.invalidResponse }
        let data = type == "CAA" ? CloudflareCAAData(flags: UInt8(flags)!, tag: tag, value: value) : nil
        let encoded = data.map { "\($0.flags) \($0.tag) \"" + $0.value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\"" } ?? content
        let address = ["A", "AAAA", "CNAME"].contains(type)
        return CloudflareDNSRecordInput(name: name, type: type,
            content: encoded, ttl: address && proxied ? 1 : seconds, proxied: address ? proxied : originalProxy,
            priority: type == "MX" ? UInt16(priority) : nil, data: data)
    }
}

struct CloudflareAuthorizationStart: Codable, Sendable {
    enum Receipt: String, Sendable { case received, denied, failed }
    let id: String
    let authorization_url: String
    let return_url: String
    let expires_at: UInt64

    func validatedURLs() throws -> (provider: URL, destination: URL) {
        guard CloudflareAuthorization.validID(id), Double(expires_at) > Date().timeIntervalSince1970,
              authorization_url.utf8.count <= 8192, return_url.utf8.count <= 2048,
              let provider = URLComponents(string: authorization_url),
              Self.secure(provider), provider.host == "dash.cloudflare.com",
              provider.percentEncodedPath == "/oauth2/auth",
              let destination = URLComponents(string: return_url), Self.secure(destination),
              let host = destination.host, DNSRecord.validName(host),
              host == "basstok.com" || host.hasSuffix(".basstok.com"),
              destination.percentEncodedPath == "/oauth/cloudflare/return", destination.query == nil,
              let providerURL = provider.url, let destinationURL = destination.url
        else { throw BasstokTransportError.invalidResponse }
        return (providerURL, destinationURL)
    }

    func receipt(_ callback: URL, accountID: String, claimID: String) throws -> Receipt {
        let destination = try validatedURLs().destination
        guard callback.absoluteString.utf8.count <= 4096,
              let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false), Self.secure(parts),
              parts.host == destination.host, (parts.port ?? 443) == (destination.port ?? 443),
              parts.percentEncodedPath == "/oauth/cloudflare/return",
              let query = parts.queryItems, query.count == 3,
              Set(query.map(\.name)) == Set(["target_account_id", "claim_id", "result"]),
              query.first(where: { $0.name == "target_account_id" })?.value == accountID,
              query.first(where: { $0.name == "claim_id" })?.value == claimID,
              let result = query.first(where: { $0.name == "result" })?.value,
              let receipt = Receipt(rawValue: result)
        else { throw BasstokTransportError.invalidResponse }
        return receipt
    }

    private static func secure(_ value: URLComponents) -> Bool {
        value.scheme == "https" && value.user == nil && value.password == nil &&
            value.fragment == nil && (value.port == nil || value.port == 443)
    }
}

struct CloudflareCompletionGate {
    private(set) var consumedID: String?

    mutating func consume(_ status: CloudflareConnection, expectedID: String) -> Bool {
        guard status.available, !status.revocation_pending, !status.nativeDNSActive,
              let authorization = status.authorization, authorization.isReady,
              authorization.id == expectedID, consumedID != expectedID else { return false }
        consumedID = expectedID
        return true
    }
}


struct DomainAvailability: Decodable, Equatable, Sendable {
    enum Premium: String, Decodable, Sendable { case yes, no, unknown }
    struct Price: Decodable, Equatable, Sendable {
        let years: Int
        let currency: String
        let registrationPrice: String
        let renewalPrice: String
        enum CodingKeys: String, CodingKey {
            case years, currency, registrationPrice = "registration_price", renewalPrice = "renewal_price"
        }
    }
    let domain: String
    let available: Bool
    let premium: Premium
    let prices: [Price]

    func validated(for requested: String) throws -> Self {
        func amount(_ value: String) -> Bool {
            let parts = value.split(separator: ".", omittingEmptySubsequences: false)
            return value.utf8.count <= 24 && (1...2).contains(parts.count) && parts.allSatisfy {
                !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) }
            }
        }
        guard domain == DNSRecord.normalizedName(requested), DNSRecord.validName(domain),
              prices.count <= 10, !available || !prices.isEmpty,
              Set(prices.map(\.years)).count == prices.count,
              prices.allSatisfy({ (1...10).contains($0.years) && $0.currency == "USD" &&
                  amount($0.registrationPrice) && amount($0.renewalPrice) }) else {
            throw BasstokTransportError.invalidResponse
        }
        return self
    }
}

struct DNSClaims: Codable, Sendable { let claims: [DNSClaim] }

struct CloudflareNativeDNSPreview: Codable, Sendable {
    let source_revision: String
    let zone: DNSZone

    func validated(for claim: DNSClaim) throws -> Self {
        guard source_revision.count == 64, source_revision.allSatisfy({ "0123456789abcdef".contains($0) }),
              zone.id == claim.id, zone.apex == claim.apex, zone.generation == claim.generation,
              zone.revision == 1, zone.hosting == .native, zone.records.count <= 109,
              DNSDraft(zone: zone).bounded else { throw BasstokTransportError.invalidResponse }
        return self
    }
}
struct DNSZone: Codable, Identifiable, Equatable, Sendable {
    enum Hosting: String, Codable, Sendable { case native, cloudflare }
    let id: String
    let apex: String
    let generation: UInt64
    let revision: UInt64
    let hosting: Hosting
    let records: [DNSRecord]
}
struct DNSZones: Codable, Sendable {
    let nativeNameservers: [String]
    let zones: [DNSZone]
    enum CodingKeys: String, CodingKey { case nativeNameservers = "native_nameservers", zones }
}
struct DNSPublication: Codable, Sendable { let generation: UInt64; let records: [DNSRecord] }
struct DNSReplacement: Codable, Sendable { let revision: UInt64; let records: [DNSRecord] }

struct DNSDraft: Equatable, Sendable {
    let id: String
    let apex: String
    let generation: UInt64
    let revision: UInt64?
    var records: [DNSRecord]
    var requiresReload = false

    init(zone: DNSZone) {
        id = zone.id; apex = zone.apex; generation = zone.generation
        revision = zone.revision; records = zone.records
    }
    init(claim: DNSClaim, nameservers: [String]) {
        id = claim.id; apex = claim.apex; generation = claim.generation; revision = nil
        records = nameservers.first.map { primary in
            [DNSRecord(owner: claim.apex, ttl: 300, data: .soa(.init(primary: primary,
                mailbox: "hostmaster." + claim.apex, serial: 1, refresh: 3600, retry: 600,
                expire: 1209600, minimum: 300)))]
        } ?? []
        records += nameservers.map { DNSRecord(owner: claim.apex, ttl: 300, data: .ns(.init(target: $0))) }
    }
    var bounded: Bool {
        guard generation > 0, revision != 0, !records.isEmpty, records.count <= 4096,
              records.allSatisfy({ $0.valid(for: apex) }) else { return false }
        let bytes: Data?
        if let revision { bytes = try? JSONEncoder().encode(DNSReplacement(revision: revision, records: records)) }
        else { bytes = try? JSONEncoder().encode(DNSPublication(generation: generation, records: records)) }
        return (bytes?.count ?? Int.max) <= 1_048_576
    }
}

extension DNSRecord {
    var requiresLosslessReadOnly: Bool {
        switch data {
        case .txt(let value): return value.strings.contains { $0.unicodeScalars.contains { $0.value < 32 || (127...159).contains($0.value) } }
        case .caa(let value): return value.value.unicodeScalars.contains { $0.value < 32 || (127...159).contains($0.value) }
        default: return false
        }
    }
    static func visibleValue(_ value: String) -> String {
        value.unicodeScalars.map { scalar in
            scalar.value < 32 || (127...159).contains(scalar.value)
                ? "\\u{" + String(scalar.value, radix: 16) + "}" : String(scalar)
        }.joined()
    }
    static func normalizedName(_ name: String) -> String {
        let lower = name.lowercased()
        return lower.hasSuffix(".") ? String(lower.dropLast()) : lower
    }
    static func validName(_ name: String, root: Bool = false) -> Bool {
        if name == "." { return root }
        let canonical = normalizedName(name)
        guard !canonical.isEmpty, name.utf8.count <= 254, canonical.utf8.count <= 253,
              name.utf8.allSatisfy({ $0 < 128 }) else { return false }
        let labels = canonical.split(separator: ".", omittingEmptySubsequences: false)
        return labels.enumerated().allSatisfy { index, label in
            !label.isEmpty && label.utf8.count <= 63 &&
            ((index == 0 && label == "*") || label.utf8.allSatisfy {
                (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
            })
        }
    }
    func valid(for apex: String) -> Bool {
        let name = Self.normalizedName(owner)
        let apex = Self.normalizedName(apex)
        guard Self.validName(owner), name == apex || name.hasSuffix("." + apex), ttl <= 2_147_483_647 else { return false }
        switch data {
        case .a(let value):
            return !value.address.isEmpty && value.address.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) &&
                IPv4Address(value.address) != nil
        case .aaaa(let value):
            return !value.address.isEmpty && value.address.utf8.allSatisfy({
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) || $0 == 58 || $0 == 46
            }) && IPv6Address(value.address) != nil
        case .cname(let value): return Self.validName(value.target)
        case .ns(let value): return name == apex && Self.validName(value.target)
        case .mx(let value): return Self.validName(value.exchange, root: true) && (value.exchange != "." || value.preference == 0)
        case .txt(let value): return (1...16).contains(value.strings.count) && value.strings.allSatisfy { $0.utf8.count <= 255 }
        case .caa(let value):
            return [0, 128].contains(value.flags) && (1...255).contains(value.tag.utf8.count) &&
                value.tag.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) } &&
                2 + value.tag.utf8.count + value.value.utf8.count <= 4096
        case .soa(let value):
            return name == apex && Self.validName(value.primary) && Self.validName(value.mailbox) && value.minimum <= 2_147_483_647
        }
    }
}



enum PhoneVerificationChannel: String, Codable, Sendable { case sms, whatsapp }


struct AccountPlan: Decodable, Sendable, Equatable {
    static let monthlyAppleProductID = "com.basstok.monthly"
    enum Store: String, Decodable, Sendable { case apple, googlePlay = "google_play" }
    enum Tier: String, Decodable, Sendable { case monthly, enterprise }

    let canPurchase: Bool
    let paid: Bool
    let testPurchase: Bool
    let appAccountToken: UUID?
    let paidUntilMs: Int64?
    let checkedAtMs: Int64?
    let autoRenews: Bool
    let productID: String?
    let store: Store?
    let acknowledgementPending: Bool
    let tier: Tier?
    let enterprise: Bool
    let enterpriseProductID: String?

    enum CodingKeys: String, CodingKey {
        case canPurchase = "can_purchase", paid, testPurchase = "test_purchase"
        case appAccountToken = "app_account_token", paidUntilMs = "paid_until_ms"
        case checkedAtMs = "checked_at_ms", autoRenews = "auto_renews", productID = "product_id"
        case store, acknowledgementPending = "acknowledgement_pending", tier, enterprise
        case enterpriseProductID = "enterprise_product_id"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        canPurchase = try values.decode(Bool.self, forKey: .canPurchase)
        paid = try values.decode(Bool.self, forKey: .paid)
        testPurchase = try values.decode(Bool.self, forKey: .testPurchase)
        appAccountToken = try values.decodeIfPresent(UUID.self, forKey: .appAccountToken)
        paidUntilMs = try values.decodeIfPresent(Int64.self, forKey: .paidUntilMs)
        checkedAtMs = try values.decodeIfPresent(Int64.self, forKey: .checkedAtMs)
        autoRenews = try values.decode(Bool.self, forKey: .autoRenews)
        productID = try values.decodeIfPresent(String.self, forKey: .productID)
        store = try values.decodeIfPresent(Store.self, forKey: .store)
        acknowledgementPending = try values.decode(Bool.self, forKey: .acknowledgementPending)
        tier = try values.decodeIfPresent(Tier.self, forKey: .tier)
        enterprise = try values.decode(Bool.self, forKey: .enterprise)
        enterpriseProductID = try values.decodeIfPresent(String.self, forKey: .enterpriseProductID)
        let awaitingPublication = store == .googlePlay && acknowledgementPending && checkedAtMs == nil &&
            !canPurchase && !paid && !testPurchase && !autoRenews
        guard (!canPurchase || (appAccountToken != nil && productID != nil)),
              productID.map({ !$0.isEmpty && $0.utf8.count <= 255 }) ?? true,
              enterpriseProductID.map({ !$0.isEmpty && $0.utf8.count <= 255 && $0 != productID }) ?? true,
              !enterprise || (tier == .enterprise && paid && !testPurchase && store == .apple),
              checkedAtMs.map({ $0 > 0 && $0 <= 253_402_300_799_000 }) ?? true,
              (store != nil) == (checkedAtMs != nil) || awaitingPublication,
              store == nil || appAccountToken != nil,
              store != nil || (!paid && !testPurchase && !autoRenews),
              !acknowledgementPending || store == .googlePlay,
              paid == (paidUntilMs != nil),
              !paid || (checkedAtMs != nil && paidUntilMs! > checkedAtMs! && paidUntilMs! <= 253_402_300_799_000)
        else { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid plan state")) }
    }

    var isPaid: Bool { paidUntilMs.map { Date(timeIntervalSince1970: Double($0) / 1_000) > Date() } ?? false }

    var displayName: String { isPaid ? (tier == .enterprise ? "Enterprise" : "Paid plan") : "Free plan" }

    var canUseAppleStore: Bool { canPurchase && store != .googlePlay }

    func acceptsPurchase(productID: String, accountToken: UUID?) -> Bool {
        canUseAppleStore && (self.productID == productID || enterpriseProductID == productID) &&
            appAccountToken != nil && appAccountToken == accountToken
    }

    static func validTransactionID(_ value: String) -> Bool {
        (1...32).contains(value.utf8.count) && value.utf8.first != 48 && value.utf8.allSatisfy { (48...57).contains($0) }
    }
}


struct CallingCredit: Decodable, Equatable, Sendable {
    enum PurchaseStatus: String, Decodable, Sendable {
        case credited, pending, refunded, test
    }

    let availableUSDMicros: UInt64
    let creditUSDMicros: UInt64
    let appleProductID: String?
    let appleReconciliationProductID: String?
    let appAccountToken: UUID?
    let purchaseStatus: PurchaseStatus?

    private enum Keys: String, CodingKey {
        case currency, availableUSDMicros = "available_usd_micros", creditUSDMicros = "credit_usd_micros"
        case appleProductID = "apple_product_id", appAccountToken = "app_account_token", purchaseStatus = "purchase_status"
        case appleReconciliationProductID = "apple_reconciliation_product_id"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        availableUSDMicros = try values.decode(UInt64.self, forKey: .availableUSDMicros)
        creditUSDMicros = try values.decode(UInt64.self, forKey: .creditUSDMicros)
        appleProductID = try values.decodeIfPresent(String.self, forKey: .appleProductID)
        appleReconciliationProductID = try values.decodeIfPresent(String.self, forKey: .appleReconciliationProductID)
        appAccountToken = try values.decodeIfPresent(UUID.self, forKey: .appAccountToken)
        purchaseStatus = try values.decodeIfPresent(PurchaseStatus.self, forKey: .purchaseStatus)
        guard try values.decode(String.self, forKey: .currency) == "USD", creditUSDMicros > 0,
              appleReconciliationProductID.map({ !$0.isEmpty && $0.utf8.count <= 255 }) ?? true,
              appleReconciliationProductID == nil || appAccountToken != nil,
              appleProductID == nil || appleProductID == appleReconciliationProductID else {
            throw BasstokTransportError.invalidResponse
        }
    }

    func acceptsApplePurchase(productID: String, accountToken: UUID?) -> Bool {
        appleReconciliationProductID == productID && appAccountToken != nil && accountToken == appAccountToken
    }
}

struct MemberPhone: Codable, Sendable, Equatable {
    struct Verified: Codable, Sendable, Equatable {
        let phoneNumber: String
        let countryCode: String
        let verifiedAt: String
        var channel: PhoneVerificationChannel = .sms
        enum CodingKeys: String, CodingKey {
            case phoneNumber = "phone_number", countryCode = "country_code", verifiedAt = "verified_at", channel
        }
    }
    struct Pending: Codable, Sendable, Equatable {
        let verificationId: String
        let phoneNumber: String
        let expiresAt: String
        var channel: PhoneVerificationChannel = .sms
        enum CodingKeys: String, CodingKey {
            case verificationId = "verification_id", phoneNumber = "phone_number", expiresAt = "expires_at", channel
        }
    }
    let available: Bool
    let allowedCountries: [String]
    let verifiedPhone: Verified?
    let pending: Pending?
    var channels: [PhoneVerificationChannel] = [.sms]
    var recoveryAvailable: Bool? = nil
    enum CodingKeys: String, CodingKey {
        case available, allowedCountries = "allowed_countries", verifiedPhone = "verified_phone", pending, channels
        case recoveryAvailable = "recovery_available"
    }
    var canRecover: Bool { recoveryAvailable == true && verifiedPhone != nil }
    var canVerify: Bool {
        available && !allowedCountries.isEmpty && allowedCountries.count <= 3 &&
            Set(allowedCountries).count == allowedCountries.count &&
            allowedCountries.allSatisfy { ["US", "PY", "DE"].contains($0) }
    }
    var canRequest: Bool { canVerify && !channels.isEmpty && Set(channels).count == channels.count }
    static func validNumber(_ value: String) -> Bool {
        value.utf8.count >= 8 && PhoneCall.validNumber(value)
    }
    static func validCode(_ value: String) -> Bool {
        (5...6).contains(value.utf8.count) && validCodeInput(value)
    }
    static func validCodeInput(_ value: String) -> Bool {
        value.utf8.count <= 6 && value.utf8.allSatisfy { (48...57).contains($0) }
    }
    static func automaticallyCompletesCode(_ value: String) -> Bool {
        value.utf8.count == 6 && validCode(value)
    }
    func acceptsNumber(_ value: String) -> Bool {
        canVerify && Self.validNumber(value) && allowedCountries.contains { country in
            switch country {
            case "US": value.hasPrefix("+1") && value.utf8.count == 12
            case "PY": value.hasPrefix("+595") && value.utf8.count > 4
            case "DE": value.hasPrefix("+49") && value.utf8.count > 3
            default: false
            }
        }
    }
}

enum MemberPhoneAction: Sendable {
    case load
    case request(String, channel: PhoneVerificationChannel = .sms, voiceCallerIDConsent: Bool = false)
    case complete(String, String), remove
}

struct AccountContext: Codable, Equatable, Sendable {
    let accountID: String
    let authenticationOrigin: String
    let requiredTermsVersion: String

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case authenticationOrigin = "authentication_origin"
        case requiredTermsVersion = "required_terms_version"
    }
}

struct Account: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let name: String
    let systemLabels: [SystemLabel]
    let notificationsPaused: Bool
    let membershipAdmission: MembershipAdmission

    let pictureAssetID: String?

    init(id: String, name: String, systemLabels: [SystemLabel] = [], notificationsPaused: Bool = false,
         membershipAdmission: MembershipAdmission = .open, pictureAssetID: String? = nil) {
        self.id = id
        self.name = name
        self.systemLabels = systemLabels
        self.notificationsPaused = notificationsPaused
        self.membershipAdmission = membershipAdmission
        self.pictureAssetID = pictureAssetID
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        notificationsPaused = try values.decode(Bool.self, forKey: .notificationsPaused)
        membershipAdmission = try values.decode(MembershipAdmission.self, forKey: .membershipAdmission)
        pictureAssetID = try values.decodeIfPresent(String.self, forKey: .pictureAssetID)
        if let pictureAssetID, UUID(uuidString: pictureAssetID)?.uuidString.lowercased() != pictureAssetID {
            throw BasstokTransportError.invalidResponse
        }
        systemLabels = try values.decodeSystemLabels(
            forKey: .systemLabels,
            target: .account,
            required: false
        )
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case systemLabels = "system_labels"
        case notificationsPaused = "notifications_paused"
        case membershipAdmission = "membership_admission"
        case pictureAssetID = "picture_asset_id"
    }
}

// This foreground presentation is not
// part of saved community snapshots. Credential inputs are encode-only.
struct CustomerStorageTarget: Codable, Equatable, Sendable {
    let endpoint: String
    let region: String
    let bucket: String
}

struct AccountStorage: Decodable, Equatable, Sendable {
    enum Custody: String, Decodable, Sendable { case managed, transferring, customerOwned = "customer_owned" }
    struct Transfer: Decodable, Equatable, Sendable {
        let objectsCopied: UInt64
        let bytesCopied: UInt64
        enum CodingKeys: String, CodingKey { case objectsCopied = "objects_copied", bytesCopied = "bytes_copied" }
    }
    let custody: Custody
    let target: CustomerStorageTarget?
    let transfer: Transfer?

    enum CodingKeys: String, CodingKey { case custody, target, transfer }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        custody = try values.decode(Custody.self, forKey: .custody)
        target = values.contains(.target) ? try values.decode(CustomerStorageTarget.self, forKey: .target) : nil
        transfer = values.contains(.transfer) ? try values.decode(Transfer.self, forKey: .transfer) : nil
        guard (custody != .managed) == (target != nil), (custody == .transferring) == (transfer != nil) else {
            throw DecodingError.dataCorruptedError(forKey: .target, in: values,
                debugDescription: localized("Storage location does not match custody."))
        }
    }
}

struct CustomerStorageInput: Encodable, Sendable {
    struct Credentials: Encodable, Sendable {
        let accessKeyID: String
        let secretAccessKey: String
        let sessionToken: String?
        enum CodingKeys: String, CodingKey {
            case accessKeyID = "access_key_id", secretAccessKey = "secret_access_key"
            case sessionToken = "session_token"
        }
    }
    let target: CustomerStorageTarget
    let credentials: Credentials
}

enum SmtpSecurity: String, Codable, Sendable { case implicitTLS = "implicit_tls", startTLS = "starttls" }
struct SmtpEndpoint: Codable, Equatable, Sendable {
    var sender: String
    var host: String
    var port: UInt16
    var security: SmtpSecurity

    static func validHost(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 253 &&
            value.range(of: "^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$", options: .regularExpression) != nil
    }

    var isValid: Bool { newMessageEmailAddress(sender) == sender && Self.validHost(host) && port > 0 }
}
struct AccountEmailSettings: Decodable, Sendable { let smtp: SmtpEndpoint? }
struct EmailDNSRecord: Codable, Equatable, Sendable {
    let name: String
    let type: String
    let value: String
    let priority: UInt16?
}
struct EmailDNSCheck: Encodable, Sendable {
    let claim_id: String
    let generation: UInt64
    let record: EmailDNSRecord
}
struct EmailDNSObservation: Decodable, Sendable {
    enum Status: String, Decodable, Sendable {
        case matched, notFound = "not_found", different, unavailable
        var message: String {
            switch self {
            case .matched: return localized("The expected record was found.")
            case .notFound: return localized("No matching record type was found at this exact name.")
            case .different: return localized("Records were found, but their values differ.")
            case .unavailable: return localized("DNS could not be checked. Try again later.")
            }
        }
    }
    let status: Status
}
struct AccountEmailInput: Encodable, Sendable {
    struct Credentials: Encodable, Sendable { let username: String; let password: String }
    let endpoint: SmtpEndpoint
    let credentials: Credentials
    var isValid: Bool {
        endpoint.isValid && !credentials.username.isEmpty && credentials.username.utf8.count <= 512 &&
            credentials.username.utf8.allSatisfy({ (33...126).contains($0) }) &&
            !credentials.password.isEmpty && credentials.password.utf8.count <= 1024 &&
            !credentials.password.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }
}

struct ConnectionCheckResult: Decodable, Sendable {
    let verified: Bool
}

// This is the public
// geography of a Topic, not a person's device location.
struct TopicLocation: Codable, Equatable, Hashable, Sendable {
    let latitude: Double
    let longitude: Double

    var isValid: Bool {
        latitude.isFinite && longitude.isFinite &&
            (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }
}

struct Label: Codable, Equatable, Sendable, Identifiable, Hashable {
    let id: String
    let name: String
    let location: TopicLocation?

    init(id: String, name: String, location: TopicLocation? = nil) {
        self.id = id; self.name = name
        self.location = location.flatMap { $0.isValid ? $0 : nil }
    }

    private enum CodingKeys: String, CodingKey { case id, name, location }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let point = try? values.decode(TopicLocation.self, forKey: .location)
        self.init(id: try values.decode(String.self, forKey: .id),
                  name: try values.decode(String.self, forKey: .name), location: point)
    }
}

// Point reads alone carry authored context.
struct TopicOverview: Decodable, Equatable, Sendable {
    let body: String
    let updatedAt: String
    enum CodingKeys: String, CodingKey {
        case body
        case updatedAt = "updated_at"
    }
}

struct NewsMediaLink: Codable, Equatable, Hashable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable {
        case pdf, video, audio
    }

    let url: String
    let label: String
    let kind: Kind
}

struct TopicDetail: Decodable, Sendable {
    let id: String
    let name: String
    let overview: TopicOverview?
    let mediaLinks: [NewsMediaLink]?

    enum CodingKeys: String, CodingKey {
        case id, name, overview
        case mediaLinks = "media_links"
    }
}

struct CanonicalReference: Codable, Equatable, Sendable, Hashable {
    let id: String
}

struct Authorship: Codable, Equatable, Sendable, Hashable {
    let memberID: String?
    let displayName: String?

    var hasAuthor: Bool { memberID != nil || displayName?.isEmpty == false }

    init(memberID: String?, displayName: String?) {
        precondition(
            memberID == nil || displayName != nil,
            localized("Linked Authorship requires a display-name snapshot.")
        )
        self.memberID = memberID
        self.displayName = displayName
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let memberID = try values.decodeIfPresent(String.self, forKey: .memberID)
        let displayName = try values.decodeIfPresent(String.self, forKey: .displayName)
        guard memberID == nil || displayName != nil else {
            throw DecodingError.dataCorruptedError(
                forKey: .displayName,
                in: values,
                debugDescription: localized("Linked Authorship requires a display-name snapshot.")
            )
        }
        self.memberID = memberID
        self.displayName = displayName
    }

    enum CodingKeys: String, CodingKey {
        case memberID = "member_id"
        case displayName = "display_name"
    }
}

struct Engagement: Codable, Equatable, Sendable, Hashable {
    let views: UInt64
}

enum SystemLabel: String, Codable, Equatable, Sendable, Hashable {
    case supporter = "supporter"
    case team = "team"
    case moderator = "moderator"
    case manager = "manager"
    case membersOnly = "members_only"
    case supportersOnly = "supporters_only"
    case teamOnly = "team_only"
    case needsReview = "needs_review"
    case hidden = "hidden"
    case repliesPaused = "replies_paused"
    case featured = "featured"
}

private enum SystemLabelTarget: String {
    case account
    case content
    case comment
    case member

    func admits(_ label: SystemLabel) -> Bool {
        switch (self, label) {
        case (.account, .membersOnly),
             (.account, .supportersOnly),
             (.account, .teamOnly),
             (.content, .membersOnly),
             (.content, .supportersOnly),
             (.content, .teamOnly),
             (.content, .needsReview),
             (.content, .hidden),
             (.content, .repliesPaused),
             (.content, .featured),
             (.comment, .needsReview),
             (.comment, .hidden),
             (.member, .supporter),
             (.member, .team),
             (.member, .moderator),
             (.member, .manager):
            true
        default:
            false
        }
    }
}

private enum SystemLabelSlot: Hashable {
    case role
    case audience
    case moderation
}

private extension SystemLabel {
    var exclusiveSlot: SystemLabelSlot? {
        switch self {
        case .team, .moderator, .manager:
            .role
        case .membersOnly, .supportersOnly, .teamOnly:
            .audience
        case .needsReview, .hidden:
            .moderation
        case .supporter, .repliesPaused, .featured:
            nil
        }
    }
}

private extension KeyedDecodingContainer {
    func decodeSystemLabels(
        forKey key: Key,
        target: SystemLabelTarget,
        required: Bool = true
    ) throws -> [SystemLabel] {
        let labels: [SystemLabel] = if required || contains(key) {
            try decode([SystemLabel].self, forKey: key)
        } else {
            []
        }

        var seen: Set<SystemLabel> = []
        var occupiedSlots: Set<SystemLabelSlot> = []
        for label in labels {
            guard target.admits(label) else {
                throw DecodingError.dataCorruptedError(
                    forKey: key,
                    in: self,
                    debugDescription: localized("System Label '{0}' is not valid for {1}.", label.rawValue, target.rawValue)
                )
            }
            guard seen.insert(label).inserted else {
                throw DecodingError.dataCorruptedError(
                    forKey: key,
                    in: self,
                    debugDescription: localized("System Label '{0}' is duplicated.", label.rawValue)
                )
            }
            if let slot = label.exclusiveSlot,
               !occupiedSlots.insert(slot).inserted {
                throw DecodingError.dataCorruptedError(
                    forKey: key,
                    in: self,
                    debugDescription: localized("System Label set contains conflicting values in one fixed slot.")
                )
            }
        }
        return labels
    }
}

// The current Account's publishing
// identity is supplied with its readable stories; it is not another tenant.
struct Channel: Decodable, Equatable, Sendable, Hashable, Identifiable {
    let accountID: String
    let name: String
    var picture: CanonicalReference? = nil
    var id: String { accountID }
    private enum CodingKeys: String, CodingKey { case accountID = "account_id"; case name, picture }
}

struct TodayPage: Decodable, Sendable {
    let owner: MemberIdentity
    let channel: Channel
    let items: [StorySummary]
    let nextOffset: UInt64?
    private enum CodingKeys: String, CodingKey { case owner, channel, items; case nextOffset = "next_offset" }
}

struct Story: Codable, Equatable, Sendable, Identifiable, Hashable {
    let id: String
    let title: String
    let body: String
    let labels: [CanonicalReference]
    let systemLabels: [SystemLabel]
    let authorship: Authorship
    let createdAt: String?
    let updatedAt: String?
    let engagement: Engagement
    let assets: [CanonicalReference]
    var attribution: String? = nil
    var publicPath: String? = nil
    var mediaLinks: [NewsMediaLink]? = nil

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case body
        case labels
        case systemLabels = "system_labels"
        case authorship
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case engagement
        case assets
        case attribution
        case publicPath = "public_path"
        case mediaLinks = "media_links"
    }
}

extension Story {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        body = try values.decode(String.self, forKey: .body)
        labels = try values.decode([CanonicalReference].self, forKey: .labels)
        systemLabels = try values.decodeSystemLabels(
            forKey: .systemLabels,
            target: .content
        )
        authorship = try values.decode(Authorship.self, forKey: .authorship)
        createdAt = try values.decodeIfPresent(String.self, forKey: .createdAt)
        updatedAt = try values.decodeIfPresent(String.self, forKey: .updatedAt)
        engagement = try values.decode(Engagement.self, forKey: .engagement)
        assets = try values.decode([CanonicalReference].self, forKey: .assets)
        attribution = try values.decodeIfPresent(String.self, forKey: .attribution)
        publicPath = try values.decodeIfPresent(String.self, forKey: .publicPath)
        mediaLinks = try values.decodeIfPresent([NewsMediaLink].self, forKey: .mediaLinks)
    }
}

// Credit is factual Asset metadata, not Markdown.
struct PhotoCredit: Codable, Equatable, Sendable, Hashable {
    let creators: [String]
    let sourceURL: String
    let license: String
    let licenseURL: String?
    let modifications: String?
    let notice: String?
    let context: String?

    enum CodingKeys: String, CodingKey {
        case creators, license, modifications, notice, context
        case sourceURL = "source_url"
        case licenseURL = "license_url"
    }

    var residentMetadataBytes: Int {
        (creators + [sourceURL, license, licenseURL ?? "", modifications ?? "", notice ?? "", context ?? ""])
            .reduce(0) { $0 + $1.utf8.count } + creators.count * MemoryLayout<String>.stride
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        creators = try values.decode([String].self, forKey: .creators)
        sourceURL = try values.decode(String.self, forKey: .sourceURL)
        license = try values.decode(String.self, forKey: .license)
        licenseURL = try values.decodeIfPresent(String.self, forKey: .licenseURL)
        modifications = try values.decodeIfPresent(String.self, forKey: .modifications)
        notice = try values.decodeIfPresent(String.self, forKey: .notice)
        context = try values.decodeIfPresent(String.self, forKey: .context)
        func validText(_ value: String, maximum: Int) -> Bool {
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                value.utf8.count <= maximum && value.utf8.allSatisfy { $0 >= 32 && $0 != 127 }
        }
        guard (1...8).contains(creators.count),
              creators.allSatisfy({ validText($0, maximum: 256) }),
              Self.link(sourceURL) != nil, validText(license, maximum: 128),
              licenseURL.map({ Self.link($0) != nil }) ?? true,
              modifications.map({ validText($0, maximum: 512) }) ?? true,
              notice.map({ validText($0, maximum: 1024) }) ?? true,
              context.map({ validText($0, maximum: 512) }) ?? true else {
            throw BasstokTransportError.invalidResponse
        }
    }

    static func link(_ value: String) -> URL? {
        guard value.hasPrefix("https://"), value.utf8.count <= 2048,
              value.utf8.allSatisfy({ $0 > 32 && $0 != 127 && $0 != 92 }),
              let components = URLComponents(string: value), components.scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              let url = URL(string: value, encodingInvalidCharacters: false) else { return nil }
        return url
    }
}

// Delivery still uses a fresh
// authorized Asset read; this bounded presentation carries no delivery URL.
struct StoryLeadMedia: Codable, Equatable, Sendable, Hashable {
    let asset: CanonicalReference
    let mediaType: String
    let photoCredit: PhotoCredit?
    enum CodingKeys: String, CodingKey { case asset; case mediaType = "media_type"; case photoCredit = "photo_credit" }

    init(asset: CanonicalReference, mediaType: String, photoCredit: PhotoCredit? = nil) {
        self.asset = asset; self.mediaType = mediaType; self.photoCredit = photoCredit
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        asset = try values.decode(CanonicalReference.self, forKey: .asset)
        mediaType = try values.decode(String.self, forKey: .mediaType)
        photoCredit = try values.decodeIfPresent(PhotoCredit.self, forKey: .photoCredit)
        guard photoCredit == nil || mediaType.hasPrefix("image/"),
              !asset.id.isEmpty, asset.id.utf8.count <= 256, asset.id != "index",
              mediaType.utf8.count <= 256,
              mediaType.hasPrefix("image/") || mediaType.hasPrefix("video/"),
              let type = mediaType.split(separator: "/", omittingEmptySubsequences: false).last,
              !type.isEmpty, mediaType.split(separator: "/").count == 2,
              mediaType.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else {
            throw BasstokTransportError.invalidResponse
        }
    }
}

struct StorySummary: Codable, Equatable, Sendable, Identifiable, Hashable {
    let id: String
    let title: String
    let excerpt: String
    let labels: [CanonicalReference]
    let systemLabels: [SystemLabel]
    let authorship: Authorship
    let createdAt: String?
    let updatedAt: String?
    let engagement: Engagement
    let commentCount: UInt64
    var leadMedia: StoryLeadMedia? = nil
    var attribution: String? = nil

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case excerpt
        case labels
        case systemLabels = "system_labels"
        case authorship
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case engagement
        case commentCount = "comment_count"
        case leadMedia = "lead_media"
        case attribution
    }
}

extension StorySummary {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        excerpt = try values.decode(String.self, forKey: .excerpt)
        labels = try values.decode([CanonicalReference].self, forKey: .labels)
        systemLabels = try values.decodeSystemLabels(
            forKey: .systemLabels,
            target: .content
        )
        authorship = try values.decode(Authorship.self, forKey: .authorship)
        createdAt = try values.decodeIfPresent(String.self, forKey: .createdAt)
        updatedAt = try values.decodeIfPresent(String.self, forKey: .updatedAt)
        engagement = try values.decode(Engagement.self, forKey: .engagement)
        commentCount = try values.decode(UInt64.self, forKey: .commentCount)
        leadMedia = try values.decodeIfPresent(StoryLeadMedia.self, forKey: .leadMedia)
        attribution = try values.decodeIfPresent(String.self, forKey: .attribution)
    }

    init(content: Story, leadMedia: StoryLeadMedia? = nil) {
        self.init(
            id: content.id,
            title: content.title,
            excerpt: Self.boundedExcerpt(content.body),
            labels: content.labels,
            systemLabels: content.systemLabels,
            authorship: content.authorship,
            createdAt: content.createdAt,
            updatedAt: content.updatedAt,
            engagement: content.engagement,
            commentCount: 0,
            leadMedia: leadMedia,
            attribution: content.attribution
        )
    }

    // Match the server's bounded UTF-8 presentation when a newly committed
    // point resource is inserted optimistically before the next list refresh.
    private static func boundedExcerpt(_ body: String) -> String {
        let bytes = Array(body.utf8)
        guard bytes.count > 240 else { return body }
        var length = 240
        while length > 0, bytes[length] & 0xc0 == 0x80 {
            length -= 1
        }
        return String(decoding: bytes[..<length], as: UTF8.self) + "…"
    }
}

struct Reply: Codable, Equatable, Sendable, Identifiable, Hashable {
    let id: String
    let body: String
    let systemLabels: [SystemLabel]
    let parentID: String?
    let authorship: Authorship
    let createdAt: String?
    let updatedAt: String?
    let assets: [CanonicalReference]
    var attribution: String? = nil

    enum CodingKeys: String, CodingKey {
        case id
        case body
        case systemLabels = "system_labels"
        case parentID = "parent_id"
        case authorship
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case assets
        case attribution
    }
}

extension Reply {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        body = try values.decode(String.self, forKey: .body)
        systemLabels = try values.decodeSystemLabels(
            forKey: .systemLabels,
            target: .comment
        )
        parentID = try values.decodeIfPresent(String.self, forKey: .parentID)
        authorship = try values.decode(Authorship.self, forKey: .authorship)
        createdAt = try values.decodeIfPresent(String.self, forKey: .createdAt)
        updatedAt = try values.decodeIfPresent(String.self, forKey: .updatedAt)
        assets = try values.decode([CanonicalReference].self, forKey: .assets)
        attribution = try values.decodeIfPresent(String.self, forKey: .attribution)
    }
}

enum MemberImagePurpose: Codable, Hashable, Sendable {
    case profile, privateContact(String)
    private enum CodingKeys: String, CodingKey { case type, contactID = "contact_id" }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .type) {
        case "profile": self = .profile
        case "private_contact":
            let id = try values.decode(String.self, forKey: .contactID)
            guard id.utf8.count == 32, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw BasstokTransportError.invalidResponse
            }
            self = .privateContact(id)
        default: throw BasstokTransportError.invalidResponse
        }
    }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .profile: try values.encode("profile", forKey: .type)
        case .privateContact(let id):
            try values.encode("private_contact", forKey: .type); try values.encode(id, forKey: .contactID)
        }
    }
}

struct Asset: Codable, Equatable, Sendable, Identifiable, Hashable {
    let id: String
    let name: String
    let mediaType: String
    let size: UInt64
    let sha256: String
    let createdAt: String?
    let updatedAt: String?
    var memberImage: MemberImagePurpose? = nil
    var photoCredit: PhotoCredit? = nil

    var residentMetadataBytes: Int {
        let purposeBytes: Int
        if case .privateContact(let contactID)? = memberImage { purposeBytes = contactID.utf8.count } else { purposeBytes = 0 }
        return MemoryLayout<Self>.stride + purposeBytes + (photoCredit?.residentMetadataBytes ?? 0) + [id, name, mediaType, sha256, createdAt ?? "", updatedAt ?? ""]
            .reduce(0) { $0 + $1.utf8.count }
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case mediaType = "media_type"
        case size
        case sha256
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case memberImage = "member_image"
        case photoCredit = "photo_credit"
    }
}

struct AssetUploadProgress: Codable, Equatable, Sendable {
    let id: String
    let assetID: String
    let partSize: UInt64
    let uploadedParts: [UInt32]
    let completed: Bool
    let aborted: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case assetID = "asset_id"
        case partSize = "part_size"
        case uploadedParts = "uploaded_parts"
        case completed, aborted
    }
}

enum CallMedia: String, Codable, Equatable, Sendable {
    case audio
    case video
}

enum CallStatus: String, Codable, Equatable, Sendable {
    case ringing
    case live
    case ended
    case interrupted

    var isActive: Bool { self == .ringing || self == .live }
}

enum CallRecordingStatus: String, Codable, Equatable, Sendable {
    case off
    case awaitingConsent = "awaiting_consent"
    case recording
    case declined
}

enum CallSignalKind: String, Codable, Equatable, Sendable {
    case offer
    case answer
    case iceCandidate = "ice_candidate"
}


struct MemberIdentity: Codable, Equatable, Hashable, Sendable, Comparable {
    let accountID: String
    let memberID: String

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id", memberID = "member_id"
    }

    init(accountID: String, memberID: String) {
        self.accountID = accountID
        self.memberID = memberID
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        accountID = try values.decode(String.self, forKey: .accountID)
        memberID = try values.decode(String.self, forKey: .memberID)
        guard ActivityPush.validReference(accountID), ActivityPush.validReference(memberID) else {
            throw DecodingError.dataCorruptedError(forKey: .accountID, in: values,
                debugDescription: "Member identity requires an Account and Member")
        }
    }

    static func < (left: Self, right: Self) -> Bool {
        (left.accountID, left.memberID) < (right.accountID, right.memberID)
    }
}

struct ChatLocator: Codable, Equatable, Hashable, Sendable, Comparable {
    let ownerAccountID: String
    let chatID: String

    enum CodingKeys: String, CodingKey {
        case ownerAccountID = "owner_account_id", chatID = "chat_id"
    }

    static func < (left: Self, right: Self) -> Bool {
        (left.ownerAccountID, left.chatID) < (right.ownerAccountID, right.chatID)
    }
}

struct MessageAssetSource: Hashable, Sendable {
    let chatID: ChatLocator
    let messageID: String
}

struct AssetLocator: Hashable, Sendable {
    let ownerAccountID: String
    let assetID: String
    var messageSource: MessageAssetSource? = nil
    var readContext: StoryReadContext = .membership
}

struct BasstokContactAddress: Equatable, Sendable {
    let address: String

    init?(_ url: URL) {
        self.init(url.absoluteString)
    }

    init?(_ text: String) {
        guard text.utf8.count <= 2048 else { return nil }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "https://basstok.com/contact/"
        let address = text.hasPrefix(prefix) ? String(text.dropFirst(prefix.count)) + "@basstok.com" : text
        guard address.hasSuffix("@basstok.com") else { return nil }
        let localPart = address.dropLast("@basstok.com".count)
        guard newMessageEmailAddress(address) == address,
              (3...12).contains(localPart.utf8.count),
              localPart.utf8.allSatisfy({ (97 ... 122).contains($0) }) else { return nil }
        self.address = address
    }
}

// A typed destination for
// deliberate exact contact lookup, never evidence of a Member's identity.
enum PersonalContactTarget: Equatable, Sendable, Encodable {
    case address(BasstokContactAddress)
    case phone(String)

    init?(_ text: String) {
        if let address = BasstokContactAddress(text) { self = .address(address) }
        else if let phone = newMessagePhoneNumber(text), MemberPhone.validNumber(phone) { self = .phone(phone) }
        else { return nil }
    }

    var displayAddress: String {
        switch self {
        case let .address(value): value.address
        case let .phone(value): PhoneCall.displayNumber(value)
        }
    }

    func encode(to encoder: Encoder) throws {
        try encode(to: encoder, expectedRecipient: nil)
    }

    fileprivate func encode(to encoder: Encoder, expectedRecipient: MemberIdentity?) throws {
        enum CodingKeys: String, CodingKey { case address, phoneNumber = "phone_number", expectedRecipient = "expected_recipient" }
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(expectedRecipient, forKey: .expectedRecipient)
        switch self {
        case let .address(value): try values.encode(value.address, forKey: .address)
        case let .phone(value):
            guard MemberPhone.validNumber(value) else { throw BasstokTransportError.invalidResponse }
            try values.encode(value, forKey: .phoneNumber)
        }
    }
}

// The read-qualified
// recipient is a condition, never an alternate locator or access grant.
struct DirectChatCreationInput: Encodable, Sendable {
    let contact: PersonalContactTarget
    let expectedRecipient: MemberIdentity?

    func encode(to encoder: Encoder) throws {
        try contact.encode(to: encoder, expectedRecipient: expectedRecipient)
    }
}

// A successful exact read
// proves the qualified peer independently of whether a Chat exists yet.
struct DirectChatDiscovery: Decodable, Equatable, Sendable {
    let recipient: ChatMember
    let items: [Chat]
    let nextOffset: UInt64?

    enum CodingKeys: String, CodingKey {
        case recipient, items, nextOffset = "next_offset"
    }

    var chat: Chat? { items.first }

    func validate(source: MemberIdentity) throws {
        guard recipient.member.accountID != source.accountID, !recipient.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              recipient.displayName.utf8.count <= 256, items.count <= 1, nextOffset == nil,
              items.allSatisfy({ Self.matches($0, source: source, peer: recipient.member) }) else {
            throw BasstokTransportError.invalidResponse
        }
    }

    static func matches(_ chat: Chat, source: MemberIdentity, peer: MemberIdentity) -> Bool {
        source.accountID != peer.accountID && chat.form.isLive && chat.title == nil &&
            chat.phoneNumber == nil && chat.callingAddress == nil && chat.participants.count == 2 &&
            Set(chat.participants.map(\.member)) == Set([source, peer]) &&
            chat.ownerAccountID == min(source, peer).accountID
    }
}

struct MemberContact: Decodable, Equatable, Sendable {
    let member: MemberIdentity
    let displayName: String
    let address: String?
    let contactURL: URL?

    enum CodingKeys: String, CodingKey {
        case member, displayName = "display_name", address, contactURL = "contact_url"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        member = try values.decode(MemberIdentity.self, forKey: .member)
        displayName = try values.decode(String.self, forKey: .displayName)
        address = try values.decodeIfPresent(String.self, forKey: .address)
        contactURL = try values.decodeIfPresent(URL.self, forKey: .contactURL)
        switch (address, contactURL) {
        case (nil, nil): break
        case let (address?, contactURL?):
            guard BasstokContactAddress(address)?.address == address,
                  contactURL.absoluteString == "https://basstok.com/contact/" + String(address.prefix { $0 != "@" }) else {
                throw DecodingError.dataCorruptedError(forKey: .contactURL, in: values,
                    debugDescription: "Contact link must match the assigned Basstok address")
            }
        default:
            throw DecodingError.dataCorruptedError(forKey: .contactURL, in: values,
                debugDescription: "Contact address and link must be present together")
        }
    }
}

struct ChatParticipant: Codable, Equatable, Hashable, Sendable {
    let member: MemberIdentity

    enum CodingKeys: String, CodingKey {
        case member
    }
}

struct CallParticipant: Codable, Equatable, Sendable, Identifiable {
    let member: MemberIdentity
    let displayName: String
    let joined: Bool
    let endpointID: String?
    let outboundKbps: UInt32

    var id: MemberIdentity { member }

    enum CodingKeys: String, CodingKey {
        case member
        case displayName = "display_name"
        case joined
        case endpointID = "endpoint_id"
        case outboundKbps = "outbound_kbps"
    }

    // opaque live generation, not a credential,
    // Member identity or retained history. A live retired endpoint retains its
    // token to compare a deliberate rejoin; cold history has no token.
    static func validEndpointID(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

// An explicit never-joined decline differs from
// leaving/retrying one captured live or retired endpoint generation.
enum CallEndpointDeparture: Equatable, Sendable {
    case unjoined
    case endpoint(String)
}

struct CallSignal: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let sequence: UInt64
    let from: MemberIdentity
    let to: MemberIdentity
    let fromEndpointID: String
    let toEndpointID: String
    let kind: CallSignalKind
    let sessionDescription: String?
    let candidate: String?
    let sdpMid: String?
    let sdpMLineIndex: UInt32?

    enum CodingKeys: String, CodingKey {
        case id, sequence, kind, candidate
        case from, to
        case fromEndpointID = "from_endpoint_id", toEndpointID = "to_endpoint_id"
        case sessionDescription = "session_description"
        case sdpMid = "sdp_mid"
        case sdpMLineIndex = "sdp_m_line_index"
    }
}

// No Chat identity or authority is implied.
struct CallLocator: Codable, Equatable, Hashable, Sendable {
    let ownerAccountID: String
    let callID: String

    enum CodingKeys: String, CodingKey {
        case ownerAccountID = "owner_account_id", callID = "call_id"
    }

    var isValid: Bool { ActivityPush.validReference(ownerAccountID) && Self.validCallID(callID) }

    static func validCallID(_ value: String) -> Bool {
        guard let uuid = UUID(uuidString: value), uuid.uuidString.lowercased() == value else { return false }
        return uuid.uuid.6 & 0xf0 == 0x40 && uuid.uuid.8 & 0xc0 == 0x80
    }
}

struct CallInvitation: Equatable, Sendable {
    let id: String
    let participants: [MemberIdentity]

    init(participants: [MemberIdentity], id: String = StableIdentity.uuid()) {
        self.id = id
        self.participants = participants.sorted()
    }

    func isValid(for media: CallMedia) -> Bool {
        CallLocator.validCallID(id) && (2...(media == .video ? 4 : 8)).contains(participants.count) &&
            Set(participants).count == participants.count && participants.allSatisfy {
                ActivityPush.validReference($0.accountID) && ActivityPush.validReference($0.memberID)
            }
    }
}

struct CallIceConfiguration: Decodable, Sendable {
    struct Server: Decodable, Sendable {
        let urls: [String]
        let username: String
        let credential: String
    }

    let iceServers: [Server]
    let expiresAt: UInt64?
    let expiresInSeconds: Int?

    enum CodingKeys: String, CodingKey {
        case iceServers = "ice_servers"
        case expiresAt = "expires_at"
        case expiresInSeconds = "expires_in_seconds"
    }

    var isValid: Bool {
        if iceServers.isEmpty { return expiresAt == nil && expiresInSeconds == nil }
        guard iceServers.count == 1, let server = iceServers.first, let expiry = expiresAt, expiry > 0,
              let lifetime = expiresInSeconds, (1...600).contains(lifetime),
              (1...2).contains(server.urls.count), Set(server.urls).count == server.urls.count,
              server.username.hasPrefix("\(expiry):"),
              server.username.range(of: #"^[0-9]{1,19}:[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil,
              server.credential.range(of: #"^[A-Za-z0-9+/]{27}=$"#, options: .regularExpression) != nil
        else { return false }
        return server.urls.allSatisfy {
            $0.utf8.count <= 290 &&
                $0.range(of: #"^turns?:[a-z0-9.-]+:[0-9]{1,5}\?transport=(udp|tcp)$"#, options: .regularExpression) != nil
        }
    }
}

struct BasstokCall: Codable, Equatable, Sendable, Identifiable {
    // request-specific endpoint ownership, never
    // inferred from Member participation and never a credential or durable fact.
    enum EndpointState: String, Codable, Equatable, Sendable {
        case unjoined
        case thisSession = "this_session"
        case otherSession = "other_session"
    }
    let id: String
    let ownerAccountID: String
    let startedBy: MemberIdentity
    let media: CallMedia
    let status: CallStatus
    let endpointState: EndpointState
    let recordingStatus: CallRecordingStatus
    let recordingRequestedBy: MemberIdentity?
    let recordingConsentedMembers: [MemberIdentity]
    let participants: [CallParticipant]
    let signals: [CallSignal]
    let createdAt: String
    let expiresAt: String

    enum CodingKeys: String, CodingKey {
        case id, media, status, participants, signals
        case endpointState = "endpoint_state"
        case ownerAccountID = "owner_account_id"
        case startedBy = "started_by"
        case recordingStatus = "recording_status"
        case recordingRequestedBy = "recording_requested_by"
        case recordingConsentedMembers = "recording_consented_members"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
    }

    var locator: CallLocator { CallLocator(ownerAccountID: ownerAccountID, callID: id) }
}


// This projection contains admission/lifecycle facts, never signaling or a
// fabricated media-connected duration.
struct RecentBasstokCall: Decodable, Sendable {
    struct Participant: Decodable, Sendable {
        let member: MemberIdentity
        let displayName: String
        enum CodingKeys: String, CodingKey { case member; case displayName = "display_name" }
    }
    struct Join: Decodable, Sendable {
        let member: MemberIdentity
        let joinedAt: String
        enum CodingKeys: String, CodingKey { case member; case joinedAt = "joined_at" }
    }
    struct Completion: Decodable, Sendable {
        let endedAt: String
        enum CodingKeys: String, CodingKey { case endedAt = "ended_at" }
    }
    struct Summary: Decodable, Sendable {
        let id: String
        let ownerAccountID: String
        let startedBy: MemberIdentity
        let media: CallMedia
        let participants: [Participant]
        let createdAt: String
        let joins: [Join]
        let completion: Completion?
        enum CodingKeys: String, CodingKey {
            case id, media, participants, joins, completion
            case ownerAccountID = "owner_account_id", startedBy = "started_by", createdAt = "created_at"
        }
        var locator: CallLocator { .init(ownerAccountID: ownerAccountID, callID: id) }
    }
    let call: Summary
    let status: CallStatus
    var date: Date? { RecentPhoneCall.date(call.createdAt) }
    var isValid: Bool {
        let members = Set(call.participants.map(\.member))
        guard call.locator.isValid,
              ActivityPush.validReference(call.ownerAccountID), call.startedBy.accountID == call.ownerAccountID,
              !members.isEmpty, members.count == call.participants.count, members.contains(call.startedBy), date != nil,
              call.participants.allSatisfy({ !$0.displayName.isEmpty }),
              Set(call.joins.map(\.member)).count == call.joins.count,
              call.joins.allSatisfy({ members.contains($0.member) && RecentPhoneCall.date($0.joinedAt) != nil }) else { return false }
        if let completion = call.completion {
            return status == .ended && RecentPhoneCall.date(completion.endedAt) != nil
        }
        return status != .ended
    }
    var outcome: String {
        switch status {
        case .ringing: localized("Calling")
        case .live: localized("Active call")
        case .ended: localized("Ended")
        case .interrupted: localized("Outcome unavailable")
        }
    }
    func title(excluding member: MemberIdentity?) -> String {
        let others = call.participants.filter { $0.member != member }.map(\.displayName)
        return others.isEmpty ? localized("Basstok call") : others.joined(separator: ", ")
    }
}

enum RecentCall: Decodable, Sendable, Identifiable {
    case phone(RecentPhoneCall)
    case basstok(RecentBasstokCall)
    private enum CodingKeys: String, CodingKey { case route }
    private enum Route: String, Decodable { case phone, basstok }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(Route.self, forKey: .route) {
        case .phone: self = .phone(try RecentPhoneCall(from: decoder))
        case .basstok: self = .basstok(try RecentBasstokCall(from: decoder))
        }
    }
    var id: String {
        switch self {
        case .phone(let value): value.id
        case .basstok(let value): "basstok:\(value.call.ownerAccountID):\(value.call.id)"
        }
    }
    var isValid: Bool {
        switch self { case .phone(let value): value.isValid; case .basstok(let value): value.isValid }
    }
    var isMissed: Bool {
        switch self { case .phone(let value): value.isMissed; case .basstok: false }
    }
}

struct CallHistoryPage: Decodable, Sendable {
    let items: [RecentCall]
    let nextCursor: String?
    enum CodingKeys: String, CodingKey { case items; case nextCursor = "next_cursor" }
}

// Published endpoint results are read from the Call's retained consent, never
// from its current live recording flag or a Chat's attachment list.
struct CallRecordingItem: Decodable, Sendable, Identifiable {
    let participant: MemberIdentity
    let asset: Asset
    var id: String { asset.id }
}

struct CallRecordingPage: Decodable, Sendable {
    let items: [CallRecordingItem]
}


struct CallRecordingTarget: Codable, Equatable, Sendable {
    let call: CallLocator
    var sessionID: String { call.callID }
    let media: CallMedia

    var name: String { "call-\(sessionID).\(media == .video ? "mp4" : "m4a")" }
    var mediaType: String { media == .video ? "video/mp4" : "audio/mp4" }

    init(call: CallLocator, media: CallMedia) {
        self.call = call; self.media = media
    }
    init(call: BasstokCall) {
        self.init(call: call.locator, media: call.media)
    }
}

struct CallRecordingDeclaration: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let mediaType: String
    let size: UInt64
    let sha256: String

    enum CodingKeys: String, CodingKey {
        case id, name, size, sha256
        case mediaType = "media_type"
    }
}

enum CallRecordingUploadMethod: String, Codable, Equatable, Sendable {
    case dynamic
    case presigned
}

struct CallRecordingUpload: Codable, Equatable, Sendable {
    let assetID: String
    let method: CallRecordingUploadMethod
    let initiationURL: URL?
    let partURLs: [URL]?
    let completionURL: URL?
    let abortURL: URL?
    let expiresAt: String
    let partSize: UInt32

    enum CodingKeys: String, CodingKey {
        case assetID = "asset_id"
        case method
        case initiationURL = "initiation_url"
        case partURLs = "part_urls"
        case completionURL = "completion_url"
        case abortURL = "abort_url"
        case expiresAt = "expires_at"
        case partSize = "part_size"
    }
}

struct Member: Codable, Equatable, Sendable, Identifiable, Hashable {
    let id: String
    let handle: String
    let displayName: String
    let createdAt: String?
    let avatar: CanonicalReference?
    let systemLabels: [SystemLabel]
    let description: String?
    let attribution: String?

    init(
        id: String,
        handle: String,
        displayName: String,
        createdAt: String?,
        avatar: CanonicalReference?,
        systemLabels: [SystemLabel],
        description: String? = nil,
        attribution: String? = nil
    ) {
        self.id = id
        self.handle = handle
        self.displayName = displayName
        self.createdAt = createdAt
        self.avatar = avatar
        self.systemLabels = systemLabels
        self.description = description
        self.attribution = attribution
    }

    enum CodingKeys: String, CodingKey {
        case id
        case handle
        case displayName = "display_name"
        case createdAt = "created_at"
        case avatar
        case systemLabels = "system_labels"
        case description
        case attribution
    }
}

extension Member {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        handle = try values.decode(String.self, forKey: .handle)
        displayName = try values.decode(String.self, forKey: .displayName)
        createdAt = try values.decodeIfPresent(String.self, forKey: .createdAt)
        avatar = try values.decodeIfPresent(CanonicalReference.self, forKey: .avatar)
        description = try values.decodeIfPresent(String.self, forKey: .description)
        attribution = try values.decodeIfPresent(String.self, forKey: .attribution)
        systemLabels = try values.decodeSystemLabels(
            forKey: .systemLabels,
            target: .member
        )
    }
}

enum MemberConnectionStatus: String, Codable, Equatable, Sendable {
    case pending
    case accepted
}

struct MemberConnection: Codable, Equatable, Sendable, Hashable {
    let requester: MemberIdentity
    let recipient: MemberIdentity
    let status: MemberConnectionStatus
    let requestedAt: String
    let acceptedAt: String?

    init(
        requester: MemberIdentity,
        recipient: MemberIdentity,
        status: MemberConnectionStatus,
        requestedAt: String,
        acceptedAt: String?
    ) {
        precondition(
            requester != recipient,
            "A Member Connection requires two distinct Members."
        )
        precondition(!requestedAt.isEmpty, "A Member Connection requires its request time.")
        precondition(
            (status == .accepted) == (acceptedAt != nil),
            "A Member Connection's acceptance state is contradictory."
        )
        precondition(
            acceptedAt == nil || acceptedAt?.isEmpty == false,
            "A Member Connection's acceptance time is invalid."
        )
        self.requester = requester
        self.recipient = recipient
        self.status = status
        self.requestedAt = requestedAt
        self.acceptedAt = acceptedAt
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let requester = try values.decode(MemberIdentity.self, forKey: .requester)
        let recipient = try values.decode(MemberIdentity.self, forKey: .recipient)
        let status = try values.decode(MemberConnectionStatus.self, forKey: .status)
        let requestedAt = try values.decode(String.self, forKey: .requestedAt)
        let acceptedAt = try values.decodeIfPresent(String.self, forKey: .acceptedAt)
        guard requester != recipient,
              !requestedAt.isEmpty, (status == .accepted) == (acceptedAt != nil),
              acceptedAt == nil || acceptedAt?.isEmpty == false
        else {
            throw DecodingError.dataCorruptedError(
                forKey: .status,
                in: values,
                debugDescription: localized("Member Connection state is contradictory.")
            )
        }
        self.requester = requester
        self.recipient = recipient
        self.status = status
        self.requestedAt = requestedAt
        self.acceptedAt = acceptedAt
    }

    func involves(_ firstMemberID: MemberIdentity, _ secondMemberID: MemberIdentity) -> Bool {
        requester == firstMemberID && recipient == secondMemberID ||
            requester == secondMemberID && recipient == firstMemberID
    }

    func isIncoming(for memberID: MemberIdentity) -> Bool {
        status == .pending && recipient == memberID
    }

    enum CodingKeys: String, CodingKey {
        case requester = "requester"
        case recipient = "recipient"
        case status
        case requestedAt = "requested_at"
        case acceptedAt = "accepted_at"
    }
}

extension Collection where Element == MemberConnection {
    func connection(between firstMemberID: MemberIdentity, and secondMemberID: MemberIdentity) -> MemberConnection? {
        let matches = filter { $0.involves(firstMemberID, secondMemberID) }
        return matches.count == 1 ? matches.first : nil
    }
}

struct Principal: Codable, Equatable, Sendable {
    let memberID: String
    var admitted: Bool = true

    enum CodingKeys: String, CodingKey {
        case memberID = "member_id"
        case admitted = "admitted"
    }
}

struct ManagedApp: Codable, Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let name: String
    let description: String
    let enabled: Bool
    let scope: String
    let permissions: [String]
    let contentLabelID: String
    let contentLabelName: String?
    var welcomeMessage: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, name, description, enabled, scope, permissions
        case contentLabelID = "content_label_id"
        case contentLabelName = "content_label_name"
        case welcomeMessage = "welcome_message"
    }
}

struct ManagedAppCatalog: Codable, Equatable, Sendable {
    let available: Bool
    let items: [ManagedApp]
}

struct ManagedAppMutation: Encodable, Sendable {
    let enabled: Bool
    let scope: String
    let contentLabelID: String
    var welcomeMessage: String? = nil

    enum CodingKeys: String, CodingKey {
        case enabled, scope
        case contentLabelID = "content_label_id"
        case welcomeMessage = "welcome_message"
    }
}

struct ChatMember: Codable, Equatable, Sendable, Identifiable, Hashable {
    let member: MemberIdentity
    var id: MemberIdentity { member }
    let displayName: String
    var handle: String? = nil

    enum CodingKeys: String, CodingKey {
        case member
        case displayName = "display_name"
        case handle
    }

    var identityLabel: String? {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        guard let handle, !handle.isEmpty else { return nil }
        return "@" + handle
    }
}

// Self Chat titles, selected recipients
// and the owned Following row share the same explicit self identification.
func selfIdentityLabel(name: String) -> String {
    name == localized("You") ? name : localized("{0} (You)", name)
}

struct Participant: Codable, Equatable, Sendable, Identifiable, Hashable {
    let id: String
    let displayName: String
    var handle: String? = nil

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case handle
    }

    var identityLabel: String? {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        guard let handle, !handle.isEmpty else { return nil }
        return "@" + handle
    }
}

struct EmailSending: Decodable, Sendable {
    struct Setup: Decodable, Equatable, Sendable {
        let address: String
        let host: String
        let username: String
        let port: UInt16
        let security: SmtpSecurity
        let instructions: String
        let helpURL: URL?
        enum CodingKeys: String, CodingKey { case address, host, username, port, security, instructions, helpURL = "help_url" }
        var isValid: Bool {
            newMessageEmailAddress(address) == address && (host.isEmpty || SmtpEndpoint.validHost(host)) && port > 0 &&
                username.utf8.count <= 512 && username.utf8.allSatisfy({ (33...126).contains($0) }) &&
                !instructions.isEmpty && instructions.utf8.count <= 4096 &&
                (helpURL.map { url in
                    URLComponents(url: url, resolvingAgainstBaseURL: false).map {
                        $0.scheme == "https" && $0.host?.isEmpty == false && $0.user == nil && $0.password == nil &&
                            $0.query == nil && $0.fragment == nil && url.absoluteString.utf8.count <= 2048
                    } == true
                } ?? true)
        }
    }
    struct Sender: Decodable, Sendable {
        enum Method: String, Decodable, Sendable { case basstok, smtp, google, microsoft }
        let connectionID: String
        let address: String
        let method: Method
        let smtp: SmtpEndpoint?
        let canSend: Bool
        enum CodingKeys: String, CodingKey { case connectionID = "connection_id", address, method, smtp, canSend = "can_send" }
    }
    enum DefaultSender: Decodable, Equatable, Sendable {
        case unused, available(String), unavailable
        private enum CodingKeys: String, CodingKey { case type, connectionID = "connection_id" }
        private enum Kind: String, Decodable { case unused, available, unavailable }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let kind = try fields.decode(Kind.self, forKey: .type)
            switch kind {
            case .available: self = .available(try fields.decode(String.self, forKey: .connectionID))
            case .unused, .unavailable:
                guard !fields.contains(.connectionID) else {
                    throw DecodingError.dataCorruptedError(forKey: .connectionID, in: fields, debugDescription: "Unexpected sender identity")
                }
                self = kind == .unused ? .unused : .unavailable
            }
        }
        func isValid(senders: [Sender]) -> Bool {
            if case let .available(identity) = self { return senders.contains { $0.connectionID == identity && $0.canSend } }
            return true
        }
    }
    let canManage: Bool
    let senders: [Sender]
    let defaultSender: DefaultSender?
    let setup: Setup?
    enum CodingKeys: String, CodingKey { case canManage = "can_manage", senders, defaultSender = "default_sender", setup }

    // Initial unsaved composition only.
    func initialConnectionID(reply: Email?) -> String {
        guard canManage else { return "" }
        if let reply {
            if let received = reply.received {
                return senders.first { $0.canSend && $0.address == received.recipient }?.connectionID ?? ""
            }
            if let outgoing = reply.outgoing {
                return senders.first { $0.canSend && $0.connectionID == outgoing.connectionID && $0.address == outgoing.sender }?.connectionID ?? ""
            }
            // Historical headers do not identify an exact receiving connection.
            return ""
        }
        switch defaultSender {
        case let .available(identity): return senders.first { $0.canSend && $0.connectionID == identity }?.connectionID ?? ""
        case .unused: return senders.first { $0.canSend && $0.method == .basstok }?.connectionID ?? ""
        case .unavailable, nil: return ""
        }
    }

    func smtpSender(for address: String) -> Sender? {
        guard let separator = address.lastIndex(of: "@") else { return nil }
        let normalized = String(address[...separator]) + address[address.index(after: separator)...].lowercased()
        return senders.first { $0.smtp != nil && $0.address == normalized }
    }
}

enum EmailSendingAction: Sendable {
    case load, prepare(String), configure(AccountEmailInput, String), disconnect(String)
}

struct MailboxSmtpDraft {
    var address = ""
    var host = ""
    var username = ""
    var password = ""
    var port = "465"
    var security = SmtpSecurity.implicitTLS

    var configuration: AccountEmailInput? {
        guard let address = newMessageEmailAddress(address), let port = UInt16(port) else { return nil }
        let input = AccountEmailInput(endpoint: .init(sender: address, host: host, port: port, security: security),
            credentials: .init(username: username, password: password))
        return input.isValid ? input : nil
    }

    mutating func prepare(_ setup: EmailSending.Setup, existing: SmtpEndpoint? = nil) {
        address = setup.address
        host = existing?.host ?? setup.host
        port = String(existing?.port ?? setup.port)
        security = existing?.security ?? setup.security
        username = setup.username
        password = ""
    }

    mutating func clear() { self = Self() }
}

struct ManagedEmailState: Decodable, Sendable {
    let address: String?
    let mailboxID: String?
    let canSend: Bool
    let canReceive: Bool
    enum CodingKeys: String, CodingKey {
        case address, mailboxID = "mailbox_id", canSend = "can_send", canReceive = "can_receive"
    }
}

enum EmailBodyFormat: String, Codable, Sendable { case text, markdown }


func newMessagePhoneNumber(_ input: String) -> String? {
    guard input.utf8.count <= 64 else { return nil }
    let value = String(input.filter { !" ()-.".contains($0) })
    return PhoneCall.validNumber(value) ? value : nil
}

func newMessageEmailAddress(_ input: String) -> String? {
    let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
    let parts = value.split(separator: "@", omittingEmptySubsequences: false)
    guard value.utf8.count <= 254, parts.count == 2 else { return nil }
    let local = parts[0], domain = parts[1]
    let alphanumeric = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    let localCharacters = alphanumeric + "!#$%&'*+-/=?^_`{|}~."
    guard !local.isEmpty, local.utf8.count <= 64, !local.hasPrefix("."), !local.hasSuffix("."),
          !local.contains(".."), local.allSatisfy({ localCharacters.contains($0) }), domain.contains(".") else { return nil }
    for label in domain.split(separator: ".", omittingEmptySubsequences: false) {
        guard let first = label.first, let last = label.last, label.utf8.count <= 63,
              alphanumeric.contains(first), alphanumeric.contains(last),
              label.allSatisfy({ (alphanumeric + "-").contains($0) }) else { return nil }
    }
    return value
}


func personalEmailRecipients(_ input: String) -> [String]? {
    guard !input.isEmpty, input.utf8.count <= 5118,
          !input.utf8.contains(where: { ($0 < 32 && $0 != 9) || $0 == 127 }) else { return nil }
    let parts = input.components(separatedBy: ",")
    guard parts.count <= 20 else { return nil }
    var addresses: [String] = []
    for part in parts {
        let trimmed = part.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        guard let address = newMessageEmailAddress(trimmed), address == trimmed,
              let separator = address.firstIndex(of: "@") else { return nil }
        let normalized = String(address[...separator]) + address[address.index(after: separator)...].lowercased()
        guard !addresses.contains(normalized) else { return nil }
        addresses.append(normalized)
    }
    return addresses
}

enum EmailSendLaterTime {
    static func suggestions(after now: Date, calendar: Calendar = .current) -> [Date] {
        guard let nextDay = calendar.date(byAdding: .day, value: 1, to: now),
              let tomorrow = calendar.date(bySettingHour: 8, minute: 0, second: 0, of: nextDay) else { return [] }
        var weekday = tomorrow
        for _ in 0..<2 where calendar.isDateInWeekend(weekday) {
            guard let next = calendar.date(byAdding: .day, value: 1, to: weekday) else { return [tomorrow] }
            weekday = next
        }
        return weekday == tomorrow ? [tomorrow] : [tomorrow, weekday]
    }
}


struct MessageSMS: Codable, Equatable, Sendable, Hashable {
    enum Direction: String, Codable, Sendable { case incoming, outgoing }
    enum Status: String, Codable, Sendable { case received, unconfirmed, accepted, sent, delivered, failed }
    let from: String
    let to: String
    let direction: Direction
    let status: Status
    let text: String
}


struct MessageSIP: Codable, Equatable, Sendable, Hashable {
    enum Direction: String, Codable, Sendable { case incoming, outgoing }
    enum Status: String, Codable, Sendable { case received, unconfirmed, accepted, failed }
    let from: String
    let to: String
    let direction: Direction
    let status: Status
    let text: String
}


struct MessageFax: Codable, Equatable, Sendable, Hashable {
    enum Direction: String, Codable, Sendable { case incoming, outgoing }
    enum Status: String, Codable, Sendable { case received, unconfirmed, delivered, failed }
    let from: String
    let to: String
    let direction: Direction
    let status: Status
    let pages: Int
}

struct FaxPageInput: Encodable, Sendable {
    enum Resolution: String, Encodable, Sendable { case standard, fine }
    let width: Int
    let height: Int
    let resolution: Resolution
    let pixels: Data

    var isValid: Bool {
        [1728, 2048, 2432].contains(width) && (1...5000).contains(height) &&
            pixels.count == (width / 8) * height
    }

    enum CodingKeys: String, CodingKey {
        case width, height, resolution
        case pixels = "pixels_base64"
    }
}

struct FaxSendInput: Encodable, Sendable {
    static let maximumBodyBytes = 44_804_784
    let connectionID: String?
    let recipient: String
    let pages: [FaxPageInput]
    let assignedNumber: String?

    init(connectionID: String?, recipient: String, pages: [FaxPageInput], assignedNumber: String? = nil) {
        self.connectionID = connectionID
        self.recipient = recipient
        self.pages = pages
        self.assignedNumber = assignedNumber
    }

    var isValid: Bool {
        let validRoute: Bool
        if let connectionID {
            validRoute = connectionID.utf8.count == 64 && connectionID.utf8.allSatisfy {
                (48...57).contains($0) || (97...102).contains($0)
            } && SIPMessageInput.validRecipient(recipient)
        } else {
            validRoute = PhoneCall.validNumber(recipient)
        }
        return validRoute && assignedNumber.map { connectionID == nil && PhoneCall.validNumber($0) } != false &&
            (1...20).contains(pages.count) &&
            pages.allSatisfy(\.isValid) && pages.reduce(0, { $0 + $1.pixels.count }) <= 16 * 1024 * 1024
    }

    enum CodingKeys: String, CodingKey {
        case connectionID = "connection_id", recipient, pages, assignedNumber = "assigned_number"
    }
}

struct SIPMessageInput: Codable, Equatable, Sendable {
    let recipient: String
    let text: String

    var isValid: Bool {
        Self.validRecipient(recipient) && !text.isEmpty && text.utf8.count <= 1024 &&
            text.utf8.allSatisfy { ($0 >= 32 && $0 != 127) || [9, 10, 13].contains($0) }
    }

    static func validRecipient(_ value: String) -> Bool {
        if PhoneCall.validNumber(value) { return true }
        guard value.hasPrefix("sip:"), value.utf8.count <= 386,
              value.utf8.allSatisfy({ (33...126).contains($0) }) else { return false }
        let parts = value.dropFirst(4).split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[0].utf8.count <= 128, parts[1].utf8.count <= 253,
              parts[1].contains("."), parts[1].utf8.contains(where: { (97...122).contains($0) }),
              parts[0].utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                  [43, 45, 46, 95].contains($0) }) else { return false }
        return parts[1].split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-" &&
                label.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) || $0 == 45 }
        }
    }
}


struct ChatCalling: Decodable, Sendable {
    struct Connection: Decodable, Sendable {
        let connectionID: String
        let address: String
        let faxReceivingEnabled: Bool
        enum CodingKeys: String, CodingKey {
            case connectionID = "connection_id", address
            case faxReceivingEnabled = "fax_receiving_enabled"
        }
    }
    enum Registration: String, Decodable, Sendable {
        case notConnected = "not_connected", unavailable, connecting, reconnecting, registered
    }
    let connection: Connection?
    let canManage: Bool
    let registration: Registration
    let sipMessageAvailable: Bool
    let faxReceivingSupported: Bool
    let faxSendingAvailable: Bool
    let enterprise: Bool
    let planCheckedAtMs: Int64?
    let enterpriseUntilMs: Int64?
    enum CodingKeys: String, CodingKey {
        case connection, canManage = "can_manage", registration
        case sipMessageAvailable = "sip_message_available"
        case faxReceivingSupported = "fax_receiving_supported"
        case faxSendingAvailable = "fax_sending_available", enterprise
        case planCheckedAtMs = "plan_checked_at_ms", enterpriseUntilMs = "enterprise_until_ms"
    }
}

struct ChatCallingInput: Encodable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let registrar: String
    let username: String
    let password: String
    let port: UInt16
    let realm: String
    init(registrar: String, username: String, password: String, port: UInt16 = 5061, realm: String = "") {
        self.registrar = registrar
        self.username = username
        self.password = password
        self.port = port
        self.realm = realm
    }
    var description: String { "ChatCallingInput(redacted)" }
    var debugDescription: String { description }
}

enum ChatCallingAction: Sendable {
    case load, connect(ChatCallingInput), remove, reconnect
    case faxReceiving(connectionID: String, enabled: Bool)
}


struct PhoneDialNumber {
    let input: String
    let display: String
    let e164: String?
    let annotatedDisplay: String

    init(_ value: String, defaultRegion: String? = nil) {
        var result = BasstokPhoneNumberInput()
        let region = defaultRegion ?? ""
        let accepted = value.withCString { valueBytes in
            region.withCString { regionBytes in
                basstok_phone_number_input(valueBytes, value.utf8.count, regionBytes, region.utf8.count, &result)
            }
        }
        guard accepted else { input = value; display = value; e164 = nil; annotatedDisplay = value; return }
        input = withUnsafeBytes(of: &result.input) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
        display = withUnsafeBytes(of: &result.display) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
        let canonical = withUnsafeBytes(of: &result.e164) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
        e164 = canonical.isEmpty ? nil : canonical
        annotatedDisplay = withUnsafeBytes(of: &result.annotated_display) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
    }

    static func callingPrefix(verifiedNumber: String?) -> String? {
        guard let verifiedNumber, region(verifiedNumber: verifiedNumber) != nil else { return nil }
        var result = BasstokPhoneNumber()
        guard verifiedNumber.withCString({ basstok_phone_number_present($0, verifiedNumber.utf8.count, false, &result) }) else { return nil }
        let prefix = withUnsafeBytes(of: &result.calling_prefix) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
        return prefix.isEmpty ? nil : prefix
    }

    static func region(verifiedNumber: String?) -> String? {
        guard let verifiedNumber else { return nil }
        var result = BasstokPhoneNumber()
        let accepted = verifiedNumber.withCString {
            basstok_phone_number_present($0, verifiedNumber.utf8.count, false, &result)
        }
        guard accepted, result.valid else { return nil }
        let region = withUnsafeBytes(of: &result.region) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
        return region.count == 2 ? region : nil
    }
}


enum PhoneCallOwner: Decodable, Equatable, Sendable {
    case personal(memberID: String)
    case shared(lineID: String)

    private enum Kind: String, Decodable { case personal, shared }
    private enum CodingKeys: String, CodingKey { case type, memberID = "member_id", lineID = "line_id", obsoleteChatID = "chat_id" }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(Kind.self, forKey: .type) {
        case .personal:
            let memberID = try values.decode(String.self, forKey: .memberID)
            guard !values.contains(.lineID), !values.contains(.obsoleteChatID), !memberID.isEmpty, memberID.utf8.count <= 128 else {
                throw DecodingError.dataCorruptedError(forKey: .memberID, in: values,
                    debugDescription: "Invalid personal phone owner")
            }
            self = .personal(memberID: memberID)
        case .shared:
            let lineID = try values.decode(String.self, forKey: .lineID)
            guard !values.contains(.memberID), !values.contains(.obsoleteChatID), UUID(uuidString: lineID) != nil else {
                throw DecodingError.dataCorruptedError(forKey: .lineID, in: values,
                    debugDescription: "Invalid shared phone owner")
            }
            self = .shared(lineID: lineID)
        }
    }

    var sharedLineID: String? {
        if case .shared(let lineID) = self { return lineID }
        return nil
    }

    var isPersonal: Bool {
        if case .personal = self { return true }
        return false
    }
}


struct PhoneCallerBlockState: Decodable, Equatable, Sendable {
    let blocked: Bool
    let canChange: Bool
    enum CodingKeys: String, CodingKey { case blocked; case canChange = "can_change" }
}

struct PhoneCall: Decodable, Sendable {
    enum Direction: String, Decodable, Sendable { case incoming, outgoing }
    // The API can authorize a human session for up to 30 days. This bounds decoded values.
    static let maximumDurationSeconds: UInt64 = 30 * 24 * 60 * 60

    static func displayNumber(_ value: String) -> String { displayNumber(value, editing: false) }
    static func displayNumber(_ value: String, editing: Bool) -> String {
        var presentation = BasstokPhoneNumber()
        let accepted = value.withCString {
            basstok_phone_number_present($0, value.utf8.count, editing, &presentation)
        }
        guard accepted else { return value }
        return withUnsafeBytes(of: &presentation.display) {
            String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
        }
    }
    static func validNumber(_ value: String) -> Bool {
        value.withCString { basstok_phone_number_syntax($0, value.utf8.count) }
    }
    enum Status: String, Decodable, Sendable { case ringing, connecting, live, ended }
    enum EndReason: String, Decodable, Sendable {
        case none, cancelled, timeout, disconnected, unavailable, hangup
        case insufficientCredit = "insufficient_credit", destinationUnavailable = "destination_unavailable"
    }
    let id: String
    let owner: PhoneCallOwner
    var sharedLineID: String? { owner.sharedLineID }
    let remoteAddress: String
    let direction: Direction
    let status: Status
    let endedReason: EndReason
    let memberID: String?
    let createdAt: String
    let expiresAt: String
    var lineID: String? = nil
    var outgoingIdentity: PhoneOutgoingIdentity? = nil
    enum CodingKeys: String, CodingKey {
        case id, owner, remoteAddress = "remote_address", direction, status
        case endedReason = "ended_reason", memberID = "member_id"
        case createdAt = "created_at", expiresAt = "expires_at"
        case lineID = "line_id"
        case outgoingIdentity = "outgoing_identity"
    }
}


struct RecentPhoneCall: Decodable, Identifiable, Sendable {
    struct Completion: Decodable, Sendable {
        let endedAt: String
        let reason: PhoneCall.EndReason
        let connectedSeconds: UInt64?
        enum CodingKeys: String, CodingKey {
            case endedAt = "ended_at", reason, connectedSeconds = "connected_seconds"
        }
        var durationText: String? {
            connectedSeconds.map {
                Duration.seconds($0).formatted(
                    .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated).locale(AppLocalization.locale))
            }
        }
    }
    struct Summary: Decodable, Sendable {
        let id: String
        let owner: PhoneCallOwner
        var sharedLineID: String? { owner.sharedLineID }
        let remoteAddress: String
        let direction: PhoneCall.Direction
        let createdAt: String
        let completion: Completion?
        var lineID: String? = nil
        enum CodingKeys: String, CodingKey {
            case id, owner, remoteAddress = "remote_address", direction
            case createdAt = "created_at", completion
            case lineID = "line_id"
        }
    }
    let call: Summary
    let active: Bool
    var id: String { call.id }
    var date: Date? { Self.date(call.createdAt) }
    static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let value = formatter.date(from: text) { return value }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: text)
    }
    var isValid: Bool {
        guard id.utf8.count == 64, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              call.sharedLineID == nil || UUID(uuidString: call.sharedLineID!) != nil,
              call.lineID == nil || (call.owner.isPersonal && UUID(uuidString: call.lineID!) != nil),
              !call.remoteAddress.isEmpty, call.remoteAddress.utf8.count <= 512,
              !call.remoteAddress.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
              date != nil else { return false }
        if call.direction == .outgoing && !PhoneCall.validNumber(call.remoteAddress) { return false }
        if let completion = call.completion {
            return !active && completion.reason != .none && Self.date(completion.endedAt) != nil &&
                (completion.connectedSeconds.map { $0 <= PhoneCall.maximumDurationSeconds } ?? true)
        }
        return true
    }
    var callbackNumber: String? {
        if PhoneCall.validNumber(call.remoteAddress) { return call.remoteAddress }
        let prefix = call.remoteAddress.hasPrefix("sips:") ? "sips:" : "sip:"
        guard call.remoteAddress.hasPrefix(prefix) else { return nil }
        let parts = call.remoteAddress.dropFirst(prefix.count).split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, PhoneCall.validNumber(String(parts[0])), !parts[1].isEmpty,
              parts[1].utf8.allSatisfy({ $0 > 32 && $0 < 127 && ![34, 60, 62, 63, 35, 47, 92].contains($0) })
        else { return nil }
        return String(parts[0])
    }
    var isMissed: Bool {
        guard !active, call.direction == .incoming, let completion = call.completion,
              completion.connectedSeconds == nil else { return false }
        return completion.reason == .cancelled || completion.reason == .timeout
    }
    var outcome: String {
        if active { return localized("In progress") }
        guard let completion = call.completion else { return localized("Outcome unknown") }
        if completion.connectedSeconds != nil {
            return call.direction == .incoming ? localized("Incoming call") : localized("Outgoing call")
        }
        if isMissed { return localized("Missed call") }
        switch completion.reason {
        case .cancelled, .hangup: return localized("Cancelled")
        case .timeout: return localized("Not answered")
        default: return localized("Call failed")
        }
    }
}

struct PhoneCallAnswer: Decodable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum EndpointRole: String, Decodable, Sendable { case caller, callee }
    let call: PhoneCall
    let registrarURI: String
    let answerToken: String
    let tlsCertificatePEM: String
    let endpointRole: EndpointRole
    var description: String { "PhoneCallAnswer(redacted)" }
    var debugDescription: String { description }
    enum CodingKeys: String, CodingKey {
        case call, registrarURI = "registrar_uri", answerToken = "answer_token"
        case tlsCertificatePEM = "tls_certificate_pem"
        case endpointRole = "endpoint_role"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        call = try values.decode(PhoneCall.self, forKey: .call)
        registrarURI = try values.decode(String.self, forKey: .registrarURI)
        answerToken = try values.decode(String.self, forKey: .answerToken)
        tlsCertificatePEM = try values.decode(String.self, forKey: .tlsCertificatePEM)
        endpointRole = try values.decode(EndpointRole.self, forKey: .endpointRole)
        guard !tlsCertificatePEM.isEmpty, tlsCertificatePEM.utf8.count <= 16_384,
              !tlsCertificatePEM.utf8.contains(0) else {
            throw DecodingError.dataCorruptedError(forKey: .tlsCertificatePEM, in: values,
                debugDescription: "Invalid phone TLS identity")
        }
    }

    func setupTimeoutMilliseconds(now: Date = Date()) -> UInt32? {
        let formatter = ISO8601DateFormatter()
        let parsed = formatter.date(from: call.expiresAt)
        formatter.formatOptions.insert(.withFractionalSeconds)
        guard let expires = parsed ?? formatter.date(from: call.expiresAt) else { return nil }
        let remaining = expires.timeIntervalSince(now) * 1_000
        guard remaining >= 1 else { return nil }
        return UInt32(min(remaining, endpointRole == .caller ? 45_000 : 90_000))
    }
}



struct ChatPhoneSetup: Decodable, Sendable {
    enum State: String, Decodable, Sendable {
        case unavailable, providerAction = "provider_action", sharedProfile = "shared_profile", available, configured
    }
    let connectionID: String
    let state: State
    enum CodingKeys: String, CodingKey { case connectionID = "connection_id", state }

    static func validConnectionID(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        connectionID = try values.decode(String.self, forKey: .connectionID)
        state = try values.decode(State.self, forKey: .state)
        guard Self.validConnectionID(connectionID) else {
            throw DecodingError.dataCorruptedError(forKey: .connectionID, in: values, debugDescription: "Invalid phone connection")
        }
    }
}

struct ChatPhone: Decodable, Sendable {
    let number: String?
    let provider: String?
    let canManage: Bool
    let canSend: Bool
    let receiveState: String
    let webhookURL: String?
    let setup: ChatPhoneSetup?
    var configurableConnectionID: String? {
        guard canManage, number.map(PhoneCall.validNumber) == true, setup?.state == .available else { return nil }
        return setup?.connectionID
    }
    enum CodingKeys: String, CodingKey {
        case number, provider, setup
        case canManage = "can_manage", canSend = "can_send"
        case receiveState = "receive_state", webhookURL = "webhook_url"
    }
}

struct ChatPhoneInput: Encodable, Sendable {
    let number: String
    let apiKey: String
    let publicKey: String
    enum CodingKeys: String, CodingKey {
        case number, apiKey = "api_key", publicKey = "public_key"
    }
}

enum ChatPhoneAction: Sendable {
    case load, connect(ChatPhoneInput), remove
    case configure(String)
}

struct SMSInput: Encodable, Sendable {
    let recipient: String
    let body: String
    var service = "connected"

    var isValid: Bool {
        PhoneCall.validNumber(recipient) && ["connected", "basstok"].contains(service) &&
            !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && body.utf8.count <= 6_400 &&
            body.unicodeScalars.count <= 1_600 && body.unicodeScalars.allSatisfy {
                $0.value >= 32 && $0.value != 127 || [9, 10, 13].contains($0.value)
            }
    }

    static func validRequestID(_ value: String) -> Bool {
        guard let identity = UUID(uuidString: value), identity.uuidString.lowercased() == value else { return false }
        let bytes = identity.uuid
        return (bytes.6 & 0xf0) == 0x40 && (bytes.8 & 0xc0) == 0x80
    }

    func matches(_ message: Message) -> Bool {
        guard let sms = message.sms else { return false }
        return sms.direction == .outgoing && sms.status != .received && sms.to == recipient &&
            !sms.from.isEmpty && sms.from.utf8.count <= 64 &&
            sms.from.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 127 }
    }
}


struct ManagedTextAttempt: Sendable {
    let id: String
    let input: SMSInput

    init?(recipient: String, text: String) {
        guard let number = newMessagePhoneNumber(recipient) else { return nil }
        let input = SMSInput(recipient: number, body: text, service: "basstok")
        guard input.isValid else { return nil }
        self.id = StableIdentity.uuid()
        self.input = input
    }
}

struct ManagedSMSState: Decodable, Sendable {
    enum State: String, Decodable, Sendable {
        case notConfigured = "not_configured", paidPlanRequired = "paid_plan_required"
        case providerSetup = "provider_setup", limitReached = "limit_reached", unavailable, ready
    }
    let sender: String?
    let state: State
    let canSend: Bool
    let repliesSupported: Bool
    let messagesAvailable: UInt64?
    let fundingSource: AccountUsage.Source?
    enum CodingKeys: String, CodingKey {
        case sender, state, canSend = "can_send", repliesSupported = "replies_supported"
        case messagesAvailable = "messages_available", fundingSource = "funding_source"
    }
    var allowanceDescription: String? {
        if let messagesAvailable { return localized("{0} SMS remaining", String(messagesAvailable)) }
        return fundingSource == .monthly ? localized("SMS included with your Paid Plan") : nil
    }
    var isValid: Bool {
        if let sender, sender.isEmpty || sender.utf8.count > 64 ||
            !sender.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }) { return false }
        return (fundingSource != .trial || messagesAvailable != nil) &&
            (fundingSource != nil || messagesAvailable == nil) &&
            (!canSend || fundingSource != nil && messagesAvailable.map { $0 > 0 } != false) &&
            (!repliesSupported || sender.map(PhoneCall.validNumber) == true) && canSend == (state == .ready) &&
            (state == .notConfigured ? sender == nil : sender != nil)
    }
}


struct MessageLocation: Codable, Equatable, Sendable, Hashable {
    let latitude: Double
    let longitude: Double

    var isValid: Bool {
        latitude.isFinite && longitude.isFinite &&
            (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }

    init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        latitude = try container.decode(Double.self, forKey: .latitude)
        longitude = try container.decode(Double.self, forKey: .longitude)
        guard isValid else {
            throw DecodingError.dataCorruptedError(forKey: .latitude, in: container,
                debugDescription: "Location coordinates are outside WGS84 bounds")
        }
    }
}

private enum NonMessageEmailField: String, CodingKey, CaseIterable {
    case email, outgoingEmail = "outgoing_email", starred, author
}

private struct ChatWireKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

private func requireChatFields(_ decoder: any Decoder, _ allowed: Set<String>) throws {
    let fields = try decoder.container(keyedBy: ChatWireKey.self)
    guard Set(fields.allKeys.map(\.stringValue)).isSubset(of: allowed) else {
        throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unexpected Chat history field"))
    }
}


struct HistoricalMessageSource: Codable, Equatable, Hashable, Sendable {
    let sourceRecordID: String
    let sourcePosition: UInt64
    let sourceTime: String?
    let notes: String
    enum CodingKeys: String, CodingKey {
        case sourceRecordID = "source_record_id", sourcePosition = "source_position", sourceTime = "source_time", notes
    }
    static func validText(_ value: String, maximum: Int, empty: Bool = false) -> Bool {
        (empty || !value.isEmpty) && value.utf8.count <= maximum && !value.contains("\0")
    }
    init(sourceRecordID: String, sourcePosition: UInt64, sourceTime: String?, notes: String) {
        self.sourceRecordID = sourceRecordID; self.sourcePosition = sourcePosition
        self.sourceTime = sourceTime; self.notes = notes
    }
    init(from decoder: any Decoder) throws {
        try requireChatFields(decoder, ["source_record_id", "source_position", "source_time", "notes"])
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        sourceRecordID = try fields.decode(String.self, forKey: .sourceRecordID)
        sourcePosition = try fields.decode(UInt64.self, forKey: .sourcePosition)
        sourceTime = try fields.decodeIfPresent(String.self, forKey: .sourceTime)
        notes = try fields.decode(String.self, forKey: .notes)
        guard Self.validText(sourceRecordID, maximum: 256), sourcePosition < UInt64.max,
              sourceTime.map({ Self.validText($0, maximum: 256) }) ?? true,
              Self.validText(notes, maximum: 4096, empty: true) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid exported attribution"))
        }
    }
}

enum MessageAuthorship: Codable, Equatable, Hashable, Sendable {
    case member(MemberIdentity)
    case speaker(label: String, source: HistoricalMessageSource)
    case system(HistoricalMessageSource)
    case unclassified(HistoricalMessageSource)
    case external

    var member: MemberIdentity? { if case let .member(value) = self { value } else { nil } }
    var source: HistoricalMessageSource? {
        switch self {
        case let .speaker(_, source), let .system(source), let .unclassified(source): source
        case .member, .external: nil
        }
    }
    var sourceLabel: String? {
        switch self {
        case let .speaker(label, _): label
        case .system: localized("Notice")
        case .unclassified: localized("Imported message")
        case .member, .external: nil
        }
    }
    private enum CodingKeys: String, CodingKey { case type, accountID = "account_id", memberID = "member_id", label, source }
    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        switch try fields.decode(String.self, forKey: .type) {
        case "member":
            try requireChatFields(decoder, ["type", "account_id", "member_id"])
            self = .member(try MemberIdentity(from: decoder))
        case "speaker":
            try requireChatFields(decoder, ["type", "label", "source"])
            let label = try fields.decode(String.self, forKey: .label)
            guard HistoricalMessageSource.validText(label, maximum: 256) else { throw BasstokTransportError.invalidResponse }
            self = .speaker(label: label, source: try fields.decode(HistoricalMessageSource.self, forKey: .source))
        case "system", "unclassified":
            try requireChatFields(decoder, ["type", "source"])
            let source = try fields.decode(HistoricalMessageSource.self, forKey: .source)
            self = try fields.decode(String.self, forKey: .type) == "system" ? .system(source) : .unclassified(source)
        case "external":
            try requireChatFields(decoder, ["type"])
            self = .external
        default: throw BasstokTransportError.invalidResponse
        }
    }
    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .member(member):
            try fields.encode("member", forKey: .type)
            try fields.encode(member.accountID, forKey: .accountID); try fields.encode(member.memberID, forKey: .memberID)
        case let .speaker(label, source):
            try fields.encode("speaker", forKey: .type); try fields.encode(label, forKey: .label); try fields.encode(source, forKey: .source)
        case let .system(source): try fields.encode("system", forKey: .type); try fields.encode(source, forKey: .source)
        case let .unclassified(source): try fields.encode("unclassified", forKey: .type); try fields.encode(source, forKey: .source)
        case .external: try fields.encode("external", forKey: .type)
        }
    }
}

// The containing Chat supplies ownership.
struct MessageReplyTarget: Codable, Equatable, Sendable, Hashable {
    let messageID: String
    enum CodingKeys: String, CodingKey { case messageID = "message_id" }
    var isValid: Bool { !messageID.isEmpty && messageID.utf8.count <= 256 && !messageID.contains("\0") }
}

struct MessageReplyQuotation: Codable, Equatable, Sendable, Hashable {
    let messageID: String
    let author: MemberIdentity
    let text: String
    enum CodingKeys: String, CodingKey { case messageID = "message_id", author, text }
}

struct MessageReplyPresentation: Codable, Equatable, Sendable, Hashable {
    let quotation: MessageReplyQuotation?
}

// Request-only locator; never attached
// to the destination Message read presentation.
struct MessageForwardSource: Codable, Equatable, Hashable, Sendable {
    let ownerAccountID: String
    let chatID: String
    let messageID: String
    var chat: ChatLocator { ChatLocator(ownerAccountID: ownerAccountID, chatID: chatID) }
    enum CodingKeys: String, CodingKey {
        case ownerAccountID = "owner_account_id"
        case chatID = "chat_id"
        case messageID = "message_id"
    }
    var isValid: Bool {
        [ownerAccountID, chatID, messageID].allSatisfy { !$0.isEmpty && $0.utf8.count <= 256 && !$0.contains("\0") }
    }
}

struct Message: Codable, Equatable, Sendable, Identifiable, Hashable {
    let id: String
    let body: String
    let authorship: MessageAuthorship
    var author: MemberIdentity? { authorship.member }
    let createdAt: String?
    let updatedAt: String?
    let assets: [CanonicalReference]
    var attribution: String? = nil
    var sms: MessageSMS? = nil
    var sip: MessageSIP? = nil
    var fax: MessageFax? = nil
    var location: MessageLocation? = nil
    var deletedAt: String? = nil
    var reactionSummary: ReactionSummary? = nil
    var replyTo: MessageReplyPresentation? = nil
    var forwarded = false

    enum CodingKeys: String, CodingKey {
        case id
        case body
        case authorship
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case assets
        case attribution
        case sms, sip, fax, location
        case deletedAt = "deleted_at"
        case reactionSummary = "reaction_summary"
        case forwarded
        case replyTo = "reply_to"
    }
}

extension Message {
    var previewText: String {
        if deletedAt != nil { return localized("Message deleted") }
        if location != nil && body.isEmpty { return localized("Location") }
        if fax != nil { return localized("Fax") }
        if let sip { return localized("External account text") + ": " + sip.text }
        if body.isEmpty && !assets.isEmpty { return localized("Attachment") }
        return sms?.text ?? body
    }

    func attachmentPreview(in knownAssets: [String: Asset]) -> (text: String, symbol: String)? {
        guard body.isEmpty else { return nil }
        if location != nil { return (localized("Shared location"), "location.fill") }
        guard let reference = assets.first else { return nil }
        let mediaType = knownAssets[reference.id]?.mediaType ?? ""
        if mediaType.hasPrefix("video/") { return (localized("Video"), "video.fill") }
        if mediaType.hasPrefix("audio/") { return (localized("Voice message"), "waveform") }
        if mediaType.hasPrefix("image/") { return (localized("Photo"), "photo") }
        if mediaType == "text/vcard" { return (localized("Contact"), "person.crop.rectangle") }
        return (localized("Document"), "doc")
    }

    var canReply: Bool {
        author != nil && deletedAt == nil && sms == nil && sip == nil && fax == nil
    }

    func canDelete(currentMember: MemberIdentity?, now: Date = Date()) -> Bool {
        guard deletedAt == nil, author == currentMember, author != nil,
              sms == nil, sip == nil, fax == nil,
              let date = createdAt?.basstokDate else { return false }
        return (0...120).contains(now.timeIntervalSince(date))
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let emailFields = try decoder.container(keyedBy: NonMessageEmailField.self)
        guard !NonMessageEmailField.allCases.contains(where: emailFields.contains) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Email is not a Message"))
        }
        authorship = try container.decode(MessageAuthorship.self, forKey: .authorship)
        sms = try container.decodeIfPresent(MessageSMS.self, forKey: .sms)
        sip = try container.decodeIfPresent(MessageSIP.self, forKey: .sip)
        fax = try container.decodeIfPresent(MessageFax.self, forKey: .fax)
        location = try container.decodeIfPresent(MessageLocation.self, forKey: .location)
        deletedAt = try container.decodeIfPresent(String.self, forKey: .deletedAt)
        reactionSummary = try container.decodeIfPresent(ReactionSummary.self, forKey: .reactionSummary)
        replyTo = try container.decodeIfPresent(MessageReplyPresentation.self, forKey: .replyTo)
        forwarded = try container.decodeIfPresent(Bool.self, forKey: .forwarded) ?? false
        guard !forwarded || (authorship.member != nil && sms == nil && sip == nil && fax == nil && deletedAt == nil && replyTo == nil) else {
            throw BasstokTransportError.invalidResponse
        }
        if let summary = reactionSummary,
           !summary.isValidForMessage || (deletedAt != nil && summary.totalCount != 0) {
            throw DecodingError.dataCorruptedError(forKey: .reactionSummary, in: container,
                debugDescription: "Message reaction summary exceeds participant bounds or is inconsistent")
        }
        let external = sms?.direction == .incoming || sip?.direction == .incoming || fax?.direction == .incoming
        guard (authorship == .external) == external,
              authorship.source == nil || (sms == nil && sip == nil && fax == nil && location == nil && deletedAt == nil && (reactionSummary?.totalCount ?? 0) == 0),
              location == nil || (sms == nil && sip == nil && fax == nil),
              [sms != nil, sip != nil, fax != nil].filter({ $0 }).count <= 1,
              sms.map({ !$0.from.isEmpty && !$0.to.isEmpty }) ?? true,
              sip.map({ !$0.from.isEmpty && !$0.to.isEmpty && $0.from.utf8.count <= 512 && $0.to.utf8.count <= 512 &&
                  $0.text.utf8.count <= 8192 && (($0.direction == .incoming) == ($0.status == .received)) }) ?? true,
              fax.map({ !$0.from.isEmpty && !$0.to.isEmpty && $0.from.utf8.count <= 512 && $0.to.utf8.count <= 512 &&
                  (1...20).contains($0.pages) && (($0.direction == .incoming) == ($0.status == .received)) }) ?? true
        else {
            throw DecodingError.dataCorruptedError(
                forKey: .authorship, in: container,
                debugDescription: "Message attribution conflicts with its transport"
            )
        }
        id = try container.decode(String.self, forKey: .id)
        body = try container.decode(String.self, forKey: .body)
        createdAt = try container.decodeIfPresent(String.self, forKey: .createdAt)
        if authorship.source != nil, let createdAt, createdAt.basstokDate == nil { throw BasstokTransportError.invalidResponse }
        updatedAt = try container.decodeIfPresent(String.self, forKey: .updatedAt)
        assets = try container.decode([CanonicalReference].self, forKey: .assets)
        if deletedAt != nil && (author == nil || !body.isEmpty || !assets.isEmpty || location != nil ||
            sms != nil || sip != nil || fax != nil || deletedAt?.basstokDate == nil) {
            throw DecodingError.dataCorruptedError(forKey: .deletedAt, in: container, debugDescription: "Deleted Message contains content")
        }
        if let replyTo {
            guard canReply else { throw BasstokTransportError.invalidResponse }
            if let quote = replyTo.quotation {
                guard MessageReplyTarget(messageID: quote.messageID).isValid, quote.messageID != id,
                      !quote.text.isEmpty, quote.text.utf8.count <= 1024 else { throw BasstokTransportError.invalidResponse }
            }
        }
        attribution = try container.decodeIfPresent(String.self, forKey: .attribution)
        if fax != nil && (!body.isEmpty || assets.count != 1 || createdAt == nil || updatedAt != nil || attribution != nil) {
            throw DecodingError.dataCorruptedError(
                forKey: .fax, in: container, debugDescription: "Fax requires one immutable document Asset"
            )
        }

    }
}

struct EmailBodyPresentation: Equatable, Sendable {
    let current: String
    let quoted: String?

    init(_ body: String) {
        var offset = body.startIndex
        var fence: Character?
        while offset < body.endIndex {
            let range = body.lineRange(for: offset..<offset)
            let line = body[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                if fence == line.first { fence = nil }
                else if fence == nil { fence = line.first }
            } else if fence == nil {
                let marker = line.replacingOccurrences(of: "\\-", with: "-")
                let title = marker.trimmingCharacters(in: CharacterSet(charactersIn: "- ")).lowercased()
                if marker.hasPrefix("---"), marker.hasSuffix("---"),
                   title == "original message" || title == "forwarded message",
                   !body[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   !body[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    current = String(body[..<range.lowerBound])
                    quoted = String(body[range.lowerBound...])
                    return
                }
            }
            offset = range.upperBound
        }
        current = body
        quoted = nil
    }
}

struct EmailAddressPresentation: Equatable, Sendable {
    let name: String?
    let address: String

    init(_ value: String) {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let opening = value.lastIndex(of: "<"), value.hasSuffix(">") {
            let address = String(value[value.index(after: opening)..<value.index(before: value.endIndex)])
            let name = String(value[..<opening]).trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if address.contains("@"), !address.contains(where: \.isWhitespace), !address.contains("<") {
                self.name = name.isEmpty ? nil : name
                self.address = address
                return
            }
        }
        name = nil
        address = value
    }
}

enum EmailFolder: String, Codable, CaseIterable, Hashable, Sendable {
    case inbox, drafts, sent, archive, trash, junk

    var title: String {
        switch self {
        case .inbox: localized("Inbox")
        case .archive: localized("Archive")
        case .trash: localized("Trash")
        case .junk: localized("Junk")
        case .drafts: localized("Drafts")
        case .sent: localized("Sent")
        }
    }

    var symbol: String {
        switch self {
        case .inbox: "tray"
        case .archive: "archivebox"
        case .trash: "trash"
        case .junk: "tray.and.arrow.down"
        case .drafts: "doc"
        case .sent: "paperplane"
        }
    }
}

struct SavedCommunity: Decodable, Equatable, Sendable {
    let accountID: String
    let origin: String
    let name: String
    enum CodingKeys: String, CodingKey { case accountID = "account_id", origin, name }
}

struct MessageSearchHit: Codable, Equatable, Sendable, Identifiable {
    let ownerAccountID: String
    let chatID: String
    let messageID: String
    let excerpt: String
    let createdAt: String?
    var id: ChatDestination { ChatDestination(chatID: .init(ownerAccountID: ownerAccountID, chatID: chatID), messageID: messageID) }
    enum CodingKeys: String, CodingKey {
        case ownerAccountID = "owner_account_id", chatID = "chat_id", messageID = "message_id", excerpt, createdAt = "created_at"
    }
}

struct MessageSearchPage: Codable, Equatable, Sendable {
    let items: [MessageSearchHit]
    let nextCursor: String?

    enum CodingKeys: String, CodingKey {
        case items, nextCursor = "next_cursor"
    }

    private enum ForbiddenField: String, CodingKey {
        case offset = "next_offset"
    }

    init(items: [MessageSearchHit], nextCursor: String? = nil) {
        self.items = items
        self.nextCursor = nextCursor
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let forbidden = try decoder.container(keyedBy: ForbiddenField.self)
        guard !forbidden.contains(.offset) else {
            throw DecodingError.dataCorruptedError(forKey: .offset, in: forbidden,
                debugDescription: "Message Search requires cursor pagination")
        }
        items = try fields.decode([MessageSearchHit].self, forKey: .items)
        nextCursor = try fields.decodeIfPresent(String.self, forKey: .nextCursor)
        guard Self.validCursor(nextCursor) else {
            throw DecodingError.dataCorruptedError(forKey: .nextCursor, in: fields,
                debugDescription: "Message Search cursor is outside its bounds")
        }
    }

    static func validCursor(_ cursor: String?) -> Bool {
        cursor.map { !$0.isEmpty && $0.utf8.count <= 4096 } ?? true
    }
}


struct ChatAssetPage: Decodable, Equatable, Sendable {
    let items: [Asset]
    let nextCursor: String?

    enum CodingKeys: String, CodingKey {
        case items, nextCursor = "next_cursor"
    }

    init(items: [Asset], nextCursor: String? = nil) {
        self.items = items; self.nextCursor = nextCursor
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        items = try fields.decode([Asset].self, forKey: .items)
        nextCursor = try fields.decodeIfPresent(String.self, forKey: .nextCursor)
        guard items.count <= 50, Set(items.map(\.id)).count == items.count,
              items.allSatisfy({ !$0.id.isEmpty && $0.id.utf8.count <= 256 }),
              nextCursor.map({ !$0.isEmpty && $0.utf8.count <= 4096 }) ?? true else {
            throw BasstokTransportError.invalidResponse
        }
    }
}

struct ChatAssetWindow {
    static let maximumItems = 200
    static let maximumMetadataBytes = 16 * 1024 * 1024
    private(set) var items: [Asset] = []
    private(set) var nextCursor: String?
    private(set) var hasNewerFiles = false

    mutating func replace(with page: ChatAssetPage) {
        items = page.items; nextCursor = page.nextCursor; hasNewerFiles = false
        trim()
    }

    mutating func append(_ page: ChatAssetPage) throws {
        guard let nextCursor, page.nextCursor != nextCursor,
              Set(items.map(\.id)).isDisjoint(with: page.items.map(\.id)) else {
            throw BasstokTransportError.invalidResponse
        }
        items.append(contentsOf: page.items)
        self.nextCursor = page.nextCursor
        trim()
    }

    var residentMetadataBytes: Int { items.reduce(0) { $0 + $1.residentMetadataBytes } }

    private mutating func trim() {
        var bytes = residentMetadataBytes
        while items.count > 1, items.count > Self.maximumItems || bytes > Self.maximumMetadataBytes {
            bytes -= items.removeFirst().residentMetadataBytes
            hasNewerFiles = true
        }
    }

    mutating func remove(id: String) { items.removeAll { $0.id == id } }
}

struct ChatHistoryDeclaration: Codable, Equatable, Hashable, Sendable {
    let sourceNamespace: String
    let sourceSystem: String
    let title: String?
    let messages: UInt64
    let originalSize: UInt64
    let originalSHA256: String
    let planSHA256: String
    enum CodingKeys: String, CodingKey {
        case sourceNamespace = "source_namespace", sourceSystem = "source_system", title, messages
        case originalSize = "original_size", originalSHA256 = "original_sha256", planSHA256 = "plan_sha256"
    }
    init(from decoder: any Decoder) throws {
        try requireChatFields(decoder, ["source_namespace", "source_system", "title", "messages", "original_size", "original_sha256", "plan_sha256"])
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        sourceNamespace = try fields.decode(String.self, forKey: .sourceNamespace)
        sourceSystem = try fields.decode(String.self, forKey: .sourceSystem)
        title = try fields.decodeIfPresent(String.self, forKey: .title)
        messages = try fields.decode(UInt64.self, forKey: .messages)
        originalSize = try fields.decode(UInt64.self, forKey: .originalSize)
        originalSHA256 = try fields.decode(String.self, forKey: .originalSHA256)
        planSHA256 = try fields.decode(String.self, forKey: .planSHA256)
        guard MailboxSourceAsset.validDigest(sourceNamespace), MailboxSourceAsset.validDigest(originalSHA256), MailboxSourceAsset.validDigest(planSHA256),
              HistoricalMessageSource.validText(sourceSystem, maximum: 64), !sourceSystem.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
              title.map({ HistoricalMessageSource.validText($0, maximum: 256) }) ?? true,
              messages > 0, messages < UInt64.max, originalSize > 0 else { throw BasstokTransportError.invalidResponse }
    }
}

struct ChatHistorySource: Codable, Equatable, Hashable, Sendable {
    let id: String
    let sha256: String
    enum CodingKeys: String, CodingKey { case id, sha256 }
    init(from decoder: any Decoder) throws {
        try requireChatFields(decoder, ["id", "sha256"])
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id); sha256 = try fields.decode(String.self, forKey: .sha256)
        guard HistoricalMessageSource.validText(id, maximum: 256), MailboxSourceAsset.validDigest(sha256) else { throw BasstokTransportError.invalidResponse }
    }
}

struct PrivateChatHistoryPreparation: Decodable, Equatable, Sendable {
    let locator: ChatLocator
    let owner: MemberIdentity
    let declaration: ChatHistoryDeclaration

    private enum CodingKeys: String, CodingKey {
        case id, ownerAccountID = "owner_account_id", participants, createdBy = "created_by", form
    }
    private enum FormKeys: String, CodingKey { case type, owner, declaration, state }
    private enum StateKeys: String, CodingKey { case type }

    init(from decoder: any Decoder) throws {
        try requireChatFields(decoder, ["id", "owner_account_id", "title", "participants", "created_by",
            "created_at", "participant_members", "latest_message", "form", "attribution"])
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let chatID = try fields.decode(String.self, forKey: .id)
        let accountID = try fields.decode(String.self, forKey: .ownerAccountID)
        let formDecoder = try fields.superDecoder(forKey: .form)
        try requireChatFields(formDecoder, ["type", "owner", "declaration", "state"])
        let form = try formDecoder.container(keyedBy: FormKeys.self)
        guard try form.decode(String.self, forKey: .type) == "imported_history" else {
            throw BasstokTransportError.invalidResponse
        }
        let ownerDecoder = try form.superDecoder(forKey: .owner)
        try requireChatFields(ownerDecoder, ["account_id", "member_id"])
        owner = try MemberIdentity(from: ownerDecoder)
        declaration = try form.decode(ChatHistoryDeclaration.self, forKey: .declaration)
        let stateDecoder = try form.superDecoder(forKey: .state)
        try requireChatFields(stateDecoder, ["type"])
        let state = try stateDecoder.container(keyedBy: StateKeys.self)
        guard try state.decode(String.self, forKey: .type) == "prepared",
              HistoricalMessageSource.validText(chatID, maximum: 256), owner.accountID == accountID,
              try fields.decode(MemberIdentity.self, forKey: .createdBy) == owner,
              try fields.decode([ChatParticipant].self, forKey: .participants).map(\.member) == [owner] else {
            throw BasstokTransportError.invalidResponse
        }
        locator = ChatLocator(ownerAccountID: accountID, chatID: chatID)
    }
}

enum PrivateChatHistorySelection: Decodable, Equatable, Sendable {
    case prepared(PrivateChatHistoryPreparation)
    case published(Chat)

    private enum CodingKeys: String, CodingKey { case form }
    private enum FormKeys: String, CodingKey { case state }
    private enum StateKeys: String, CodingKey { case type }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let form = try fields.nestedContainer(keyedBy: FormKeys.self, forKey: .form)
        let state = try form.nestedContainer(keyedBy: StateKeys.self, forKey: .state)
        switch try state.decode(String.self, forKey: .type) {
        case "prepared": self = .prepared(try PrivateChatHistoryPreparation(from: decoder))
        case "published":
            let chat = try Chat(from: decoder)
            guard chat.form.imported != nil else { throw BasstokTransportError.invalidResponse }
            self = .published(chat)
        default: throw BasstokTransportError.invalidResponse
        }
    }

    func checked(owner: MemberIdentity, declaration: ChatHistoryDeclaration) throws -> Self {
        switch self {
        case let .prepared(value):
            guard value.owner == owner, value.declaration == declaration else {
                throw BasstokTransportError.invalidResponse
            }
        case let .published(chat):
            guard let imported = chat.form.imported, imported.owner == owner,
                  imported.declaration == declaration,
                  HistoricalMessageSource.validText(chat.chatID, maximum: 256) else {
                throw BasstokTransportError.invalidResponse
            }
        }
        return self
    }
}


enum ChatForm: Codable, Equatable, Hashable, Sendable {
    struct Live: Codable, Equatable, Hashable, Sendable {
        var phoneNumber: String? = nil
        var callingAddress: String? = nil
    }
    struct Imported: Codable, Equatable, Hashable, Sendable {
        let owner: MemberIdentity
        let declaration: ChatHistoryDeclaration
        let source: ChatHistorySource
        private enum CodingKeys: String, CodingKey { case owner, declaration, state }
        private enum StateKeys: String, CodingKey { case type, source }
        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let ownerDecoder = try fields.superDecoder(forKey: .owner)
            try requireChatFields(ownerDecoder, ["account_id", "member_id"])
            owner = try MemberIdentity(from: ownerDecoder)
            declaration = try fields.decode(ChatHistoryDeclaration.self, forKey: .declaration)
            let stateDecoder = try fields.superDecoder(forKey: .state)
            try requireChatFields(stateDecoder, ["type", "source"])
            let state = try stateDecoder.container(keyedBy: StateKeys.self)
            guard try state.decode(String.self, forKey: .type) == "published" else { throw BasstokTransportError.invalidResponse }
            source = try state.decode(ChatHistorySource.self, forKey: .source)
        }
        func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(owner, forKey: .owner); try fields.encode(declaration, forKey: .declaration)
            var state = fields.nestedContainer(keyedBy: StateKeys.self, forKey: .state)
            try state.encode("published", forKey: .type); try state.encode(source, forKey: .source)
        }
    }
    case live(Live)
    case importedHistory(Imported)
    var isLive: Bool { if case .live = self { true } else { false } }
    var imported: Imported? { if case let .importedHistory(value) = self { value } else { nil } }
    private enum CodingKeys: String, CodingKey { case type, phoneNumber = "phone_number", callingAddress = "calling_address" }
    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        switch try fields.decode(String.self, forKey: .type) {
        case "live":
            try requireChatFields(decoder, ["type", "phone_number", "calling_address"])
            let number = try fields.decodeIfPresent(String.self, forKey: .phoneNumber)
            let address = try fields.decodeIfPresent(String.self, forKey: .callingAddress)
            guard number.map({ HistoricalMessageSource.validText($0, maximum: 512) }) ?? true,
                  address.map({ HistoricalMessageSource.validText($0, maximum: 512) }) ?? true else { throw BasstokTransportError.invalidResponse }
            self = .live(.init(phoneNumber: number, callingAddress: address))
        case "imported_history":
            try requireChatFields(decoder, ["type", "owner", "declaration", "state"])
            self = .importedHistory(try Imported(from: decoder))
        default: throw BasstokTransportError.invalidResponse
        }
    }
    func encode(to encoder: any Encoder) throws {
        switch self {
        case let .live(value):
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode("live", forKey: .type)
            try fields.encodeIfPresent(value.phoneNumber, forKey: .phoneNumber); try fields.encodeIfPresent(value.callingAddress, forKey: .callingAddress)
        case let .importedHistory(value):
            try value.encode(to: encoder)
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode("imported_history", forKey: .type)
        }
    }
}

struct Chat: Codable, Equatable, Sendable, Identifiable, Hashable {
    let chatID: String
    let ownerAccountID: String
    let title: String?
    let participants: [ChatParticipant]
    let createdBy: MemberIdentity?
    let createdAt: String?
    let participantMembers: [ChatMember]
    var latestMessage: Message?
    var attribution: String? = nil
    var form: ChatForm
    var phoneNumber: String? { if case let .live(value) = form { value.phoneNumber } else { nil } }
    var callingAddress: String? { if case let .live(value) = form { value.callingAddress } else { nil } }

    enum CodingKeys: String, CodingKey {
        case chatID = "id"
        case title
        case participants
        case createdBy = "created_by"
        case ownerAccountID = "owner_account_id"
        case createdAt = "created_at"
        case participantMembers = "participant_members"
        case latestMessage = "latest_message"
        case form
        case attribution
    }

    var id: ChatLocator { ChatLocator(ownerAccountID: ownerAccountID, chatID: chatID) }
    var locator: ChatLocator { id }
    var activityDate: Date? {
        latestMessage?.createdAt?.basstokDate ?? (form.isLive ? createdAt?.basstokDate : nil)
    }
    func accepts(_ message: Message) -> Bool {
        if let imported = form.imported {
            return message.authorship.source.map { $0.sourcePosition < imported.declaration.messages } == true
        }
        return message.authorship.source == nil
    }
}

extension Chat {
    init(from decoder: any Decoder) throws {
        let legacy = try decoder.container(keyedBy: ChatWireKey.self)
        guard !legacy.allKeys.contains(where: { ["phone_number", "calling_address"].contains($0.stringValue) }) else { throw BasstokTransportError.invalidResponse }
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        chatID = try fields.decode(String.self, forKey: .chatID); ownerAccountID = try fields.decode(String.self, forKey: .ownerAccountID)
        title = try fields.decodeIfPresent(String.self, forKey: .title)
        participants = try fields.decode([ChatParticipant].self, forKey: .participants)
        createdBy = try fields.decodeIfPresent(MemberIdentity.self, forKey: .createdBy)
        createdAt = try fields.decodeIfPresent(String.self, forKey: .createdAt)
        participantMembers = try fields.decode([ChatMember].self, forKey: .participantMembers)
        latestMessage = try fields.decodeIfPresent(Message.self, forKey: .latestMessage)
        attribution = try fields.decodeIfPresent(String.self, forKey: .attribution)
        form = try fields.decode(ChatForm.self, forKey: .form)
        if let imported = form.imported {
            guard imported.owner.accountID == ownerAccountID, createdBy == imported.owner,
                  participants.map(\.member) == [imported.owner], participantMembers.allSatisfy({ $0.member == imported.owner }),
                  latestMessage.map({ $0.authorship.source.map { $0.sourcePosition < imported.declaration.messages } == true }) ?? true else {
                throw BasstokTransportError.invalidResponse
            }
        } else if latestMessage?.authorship.source != nil { throw BasstokTransportError.invalidResponse }
    }

    func isOwnChat(currentMember: MemberIdentity?) -> Bool {
        guard form.isLive, let currentMember else { return false }
        return participants.count == 1 && participants.first?.member == currentMember
    }


    func displayTitle(currentMember: MemberIdentity?, currentMemberName: String? = nil) -> String {
        if let imported = form.imported { return title?.nilIfEmpty ?? imported.declaration.title?.nilIfEmpty ?? localized("Imported history") }
        let twoPerson = participants.count == 2 && participants.contains { $0.member == currentMember }
        if let title, !title.isEmpty, !twoPerson { return title }
        if participants.count == 1, participants.first?.member == currentMember {
            let ownName = currentMemberName?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let name = ownName?.nilIfEmpty ?? participantMembers.first(where: { $0.member == currentMember })?.identityLabel else {
                return localized("Messages")
            }
            return selfIdentityLabel(name: name)
        }
        let names = participantMembers
            .filter { $0.member != currentMember }
            .compactMap(\.identityLabel)
        return names.isEmpty ? localized("Messages") : names.joined(separator: ", ")
    }

    func directOtherMember(currentMember: MemberIdentity?) -> MemberIdentity? {
        guard form.isLive, title == nil, let currentMember else { return nil }
        let identifiers = Set(participants.map(\.member))
        guard identifiers.count == 2, identifiers.contains(currentMember) else { return nil }
        return identifiers.first { $0 != currentMember }
    }


    func isHistoricalPersonalDirectChat(for source: MemberIdentity?) -> Bool {
        guard let source, let peer = directOtherMember(currentMember: source) else { return false }
        return DirectChatDiscovery.matches(self, source: source, peer: peer)
    }


    func isHistoricalPersonalGroup(for source: MemberIdentity?, roomsSupported: Bool) -> Bool {
        guard roomsSupported, let source, ownerAccountID == source.accountID,
              form.isLive, phoneNumber == nil, callingAddress == nil, participants.count > 2 else { return false }
        return participants.contains { $0.member == source }
    }


    func profileMember(currentMember: MemberIdentity?) -> MemberIdentity? {
        guard form.isLive, let currentMember, participants.contains(where: { $0.member == currentMember }) else { return nil }
        if participants.count == 1 { return currentMember }
        guard participants.count == 2 else { return nil }
        return participants.first { $0.member != currentMember }?.member
    }

    func canStartCall(
        currentMember: MemberIdentity?,
        connections: [MemberConnection]
    ) -> Bool {
        guard form.isLive, let currentMember else { return false }
        let identifiers = Set(participants.map(\.member))
        let others = identifiers.filter { $0 != currentMember }
        guard identifiers.contains(currentMember), !others.isEmpty else { return false }
        // Foreign two-person Chats already name the admitted personal pair.
        // Engine rechecks eligibility and blocks; the recipient still answers.
        if identifiers.count == 2, others.first?.accountID != currentMember.accountID { return true }
        return others.allSatisfy { otherMemberID in
            connections.connection(
                between: currentMember, and: otherMemberID
            )?.status == .accepted
        }
    }

    static func mostRecentlyActive(_ lhs: Chat, _ rhs: Chat) -> Bool {
        let left = lhs.activityDate ?? .distantPast
        let right = rhs.activityDate ?? .distantPast
        return left > right
    }
}

enum NotificationKind: String, Codable, Equatable, Sendable {
    case contentComment = "ContentComment"
    case message = "Message"
    case email = "Email"
    case phoneText = "PhoneText"
    case phoneFax = "PhoneFax"
    case linkedWebsite = "LinkedWebsite"
}

struct XenForoThreadNotificationTarget: Codable, Equatable, Hashable, Sendable {
    let link_id: String
    let generation: String
    let url: String
    let thread: XenForoThreadID
}
struct XenForoConversationNotificationTarget: Codable, Equatable, Hashable, Sendable {
    let link_id: String
    let generation: String
    let url: String
    let conversation: XenForoConversationID
}
private struct WebsiteNotificationField: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

// Source parents stay explicit;
// notification presentation never manufactures a canonical Chat or Message.
enum WebsiteNotificationTarget: Codable, Equatable, Hashable, Sendable {
    case thread(XenForoThreadNotificationTarget), conversation(XenForoConversationNotificationTarget)
    private enum Keys: String, CodingKey { case type, link_id, generation, url, thread, conversation }
    var link_id: String { switch self { case .thread(let value): value.link_id; case .conversation(let value): value.link_id } }
    var generation: String { switch self { case .thread(let value): value.generation; case .conversation(let value): value.generation } }
    var url: String { switch self { case .thread(let value): value.url; case .conversation(let value): value.url } }
    var resource: XenForoResource {
        switch self { case .thread(let value): .thread(value.thread); case .conversation(let value): .conversation(value.conversation) }
    }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        let raw = try decoder.container(keyedBy: WebsiteNotificationField.self)
        let keys = Set(raw.allKeys.map(\.stringValue))
        let parentKey: Keys
        switch try fields.decode(String.self, forKey: .type) {
        case "xenforo_thread":
            guard keys == ["type", "link_id", "generation", "url", "thread"] else { throw BasstokTransportError.invalidResponse }
            parentKey = .thread
            self = .thread(try XenForoThreadNotificationTarget(from: decoder))
        case "xenforo_conversation":
            guard keys == ["type", "link_id", "generation", "url", "conversation"] else { throw BasstokTransportError.invalidResponse }
            parentKey = .conversation
            self = .conversation(try XenForoConversationNotificationTarget(from: decoder))
        default: throw BasstokTransportError.invalidResponse
        }
        let parent = try fields.superDecoder(forKey: parentKey).container(keyedBy: WebsiteNotificationField.self)
        guard Set(parent.allKeys.map(\.stringValue)) == ["value"], isValid else { throw BasstokTransportError.invalidResponse }
    }
    func encode(to encoder: Encoder) throws {
        guard isValid else { throw BasstokTransportError.invalidResponse }
        var fields = encoder.container(keyedBy: Keys.self)
        try fields.encode(link_id, forKey: .link_id)
        try fields.encode(generation, forKey: .generation)
        try fields.encode(url, forKey: .url)
        switch self {
        case .thread(let value):
            try fields.encode("xenforo_thread", forKey: .type)
            try fields.encode(value.thread, forKey: .thread)
        case .conversation(let value):
            try fields.encode("xenforo_conversation", forKey: .type)
            try fields.encode(value.conversation, forKey: .conversation)
        }
    }
    var isValid: Bool {
        func token(_ value: String) -> Bool {
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard token(link_id), token(generation), validXenForoID(resource.value), url.utf8.count <= 4096,
              !url.unicodeScalars.contains(where: { $0.value <= 32 || $0.value == 127 }),
              let parsed = URLComponents(string: url), parsed.scheme == "https", parsed.host != nil,
              parsed.user == nil, parsed.password == nil, parsed.fragment == nil, !url.contains("\\") else { return false }
        let path = parsed.percentEncodedPath.lowercased()
        guard !["%2f", "%5c", "%2e"].contains(where: { path.contains($0) }) else { return false }
        if let query = parsed.percentEncodedQuery?.lowercased() {
            guard !query.contains("%"), !["token", "csrf", "password", "secret", "auth", "session", "cookie"].contains(where: { query.contains($0) }) else { return false }
        }
        return true
    }
}

enum PhoneNotificationTarget: Equatable, Hashable, Identifiable, Sendable {
    case text(String), fax(String)
    var recordID: String { switch self { case let .text(value), let .fax(value): value } }
    var id: String { switch self { case .text: "text:" + recordID; case .fax: "fax:" + recordID } }
    var isValid: Bool { UUID(uuidString: recordID)?.uuidString.lowercased() == recordID }
}

struct ActivityPush: Equatable, Sendable {
    let ownerAccountID: String?
    let accountID: String
    let memberID: String
    let notificationID: String

    init?(userInfo: [AnyHashable: Any]) {
        guard userInfo["type"] as? String == "activity",
              let account = userInfo["account_id"] as? String,
              let member = userInfo["member_id"] as? String,
              let notification = userInfo["notification_id"] as? String,
              [account, member, notification].allSatisfy(Self.validReference),
              userInfo.keys.compactMap({ $0 as? String }).count == userInfo.count,
              Set(userInfo.keys.compactMap { $0 as? String }).isSubset(of:
                ["aps", "type", "account_id", "member_id", "notification_id", "owner_account_id"]),
              userInfo["owner_account_id"] == nil || (userInfo["owner_account_id"] as? String).map(Self.validReference) == true
        else { return nil }
        ownerAccountID = userInfo["owner_account_id"] as? String
        accountID = account
        memberID = member
        notificationID = notification
    }

    static func validReference(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    func matches(accountID: String?, memberID: String?) -> Bool {
        self.accountID == accountID && self.memberID == memberID
    }
}

struct NotificationReference: Decodable, Sendable {
    let id: String
    let kind: NotificationKind
    let content_id: String?
    let comment_id: String?
    let owner_account_id: String?
    let chat_id: String?
    let message_id: String?
    let email: EmailLocator?
    let phoneTextID: String?
    let phoneFaxID: String?
    let website: WebsiteNotificationTarget?
    let read: Bool

    func destination(expectedID: String) throws -> AppDeepLink {
        guard id == expectedID, ActivityPush.validReference(id) else { throw BasstokTransportError.invalidResponse }
        switch kind {
        case .contentComment:
            guard email == nil, let content_id, let comment_id, owner_account_id == nil, chat_id == nil, message_id == nil,
                  ActivityPush.validReference(content_id), ActivityPush.validReference(comment_id)
            else { throw BasstokTransportError.invalidResponse }
            return .content(.init(contentID: content_id, commentID: comment_id))
        case .message:
            guard email == nil, let owner_account_id, let chat_id, let message_id, content_id == nil, comment_id == nil,
                  ActivityPush.validReference(owner_account_id), ActivityPush.validReference(chat_id), ActivityPush.validReference(message_id)
            else { throw BasstokTransportError.invalidResponse }
            return .chat(.init(chatID: ChatLocator(ownerAccountID: owner_account_id, chatID: chat_id), messageID: message_id))
        case .email:
            guard let email, email.sequence > 0, [email.mailbox.accountID, email.mailbox.mailboxID, email.emailID].allSatisfy(ActivityPush.validReference),
                  content_id == nil, comment_id == nil, owner_account_id == nil, chat_id == nil, message_id == nil
            else { throw BasstokTransportError.invalidResponse }
            return .email(email)
        case .phoneText, .phoneFax:
            let target: PhoneNotificationTarget? = kind == .phoneText ? phoneTextID.map(PhoneNotificationTarget.text) : phoneFaxID.map(PhoneNotificationTarget.fax)
            guard let target, target.isValid else { throw BasstokTransportError.invalidResponse }
            return .phone(target)
        case .linkedWebsite:
            guard LinkedWebsiteAvailability.enabled else { throw CancellationError() }
            guard let website, website.isValid, email == nil, content_id == nil, comment_id == nil,
                  owner_account_id == nil, chat_id == nil, message_id == nil,
                  phoneTextID == nil, phoneFaxID == nil else { throw BasstokTransportError.invalidResponse }
            return .website(website)
        }
    }
}

private enum EmailNotificationForbiddenField: String, CodingKey, CaseIterable {
    case actor, actorMemberID = "actor_member_id", actorMember = "actor_member"
    case contentID = "content_id", commentID = "comment_id", ownerAccountID = "owner_account_id"
    case chatID = "chat_id", messageID = "message_id"
    case phoneTextID = "phone_text_id", phoneFaxID = "phone_fax_id"
}

extension NotificationReference {
    private enum CodingKeys: String, CodingKey {
        case id, kind, content_id, comment_id, owner_account_id, chat_id, message_id, email, website, read
        case phoneTextID = "phone_text_id", phoneFaxID = "phone_fax_id"
    }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        kind = try fields.decode(NotificationKind.self, forKey: .kind)
        content_id = try fields.decodeIfPresent(String.self, forKey: .content_id)
        comment_id = try fields.decodeIfPresent(String.self, forKey: .comment_id)
        owner_account_id = try fields.decodeIfPresent(String.self, forKey: .owner_account_id)
        chat_id = try fields.decodeIfPresent(String.self, forKey: .chat_id)
        message_id = try fields.decodeIfPresent(String.self, forKey: .message_id)
        email = try fields.decodeIfPresent(EmailLocator.self, forKey: .email)
        phoneTextID = try fields.decodeIfPresent(String.self, forKey: .phoneTextID)
        phoneFaxID = try fields.decodeIfPresent(String.self, forKey: .phoneFaxID)
        website = try fields.decodeIfPresent(WebsiteNotificationTarget.self, forKey: .website)
        read = try fields.decode(Bool.self, forKey: .read)
        if kind == .linkedWebsite {
            let forbidden = try decoder.container(keyedBy: EmailNotificationForbiddenField.self)
            guard website?.isValid == true, !fields.contains(.email),
                  !EmailNotificationForbiddenField.allCases.contains(where: forbidden.contains) else { throw BasstokTransportError.invalidResponse }
        } else if kind == .email {
            let forbidden = try decoder.container(keyedBy: EmailNotificationForbiddenField.self)
            guard !EmailNotificationForbiddenField.allCases.contains(where: forbidden.contains) else { throw BasstokTransportError.invalidResponse }
        } else if kind == .phoneText || kind == .phoneFax {
            let forbidden = try decoder.container(keyedBy: EmailNotificationForbiddenField.self)
            let allowed: EmailNotificationForbiddenField = kind == .phoneText ? .phoneTextID : .phoneFaxID
            guard !fields.contains(.email), !EmailNotificationForbiddenField.allCases.contains(where: { $0 != allowed && forbidden.contains($0) }) else { throw BasstokTransportError.invalidResponse }
        } else if fields.contains(.email) || fields.contains(.phoneTextID) || fields.contains(.phoneFaxID) { throw BasstokTransportError.invalidResponse }
        guard kind == .linkedWebsite || website == nil else { throw BasstokTransportError.invalidResponse }
        _ = try destination(expectedID: id)
    }
}

struct MemberPrivacy: Codable, Equatable, Sendable {
    let shareProfilePhoto: Bool
    let shareReadReceipts: Bool
    var shareLastActivity: Bool = true

    enum CodingKeys: String, CodingKey {
        case shareProfilePhoto = "share_profile_photo"
        case shareReadReceipts = "share_read_receipts"
        case shareLastActivity = "share_last_activity"
    }
}


struct MemberLastActivity: Decodable, Equatable, Sendable {
    enum Recency: String, Decodable, Sendable {
        case recently
        case withinDay = "within_day"
        case withinWeek = "within_week"

        var label: String {
            switch self {
            case .recently: localized("Active recently")
            case .withinDay: localized("Last active within a day")
            case .withinWeek: localized("Last active within a week")
            }
        }
    }

    let lastActivity: Recency?

    enum CodingKeys: String, CodingKey {
        case lastActivity = "last_activity"
    }
}


enum ChatMessageWindowPosition: Equatable, Sendable {
    case latest, around(String), before(String), after(String), continuation(String)

    var name: String {
        switch self {
        case .latest: "latest"
        case .around: "around"
        case .before: "before"
        case .after: "after"
        case .continuation: "continue"
        }
    }

    var messageID: String? {
        switch self {
        case .latest, .continuation: nil
        case let .around(identifier), let .before(identifier), let .after(identifier): identifier
        }
    }

    var cursor: String? {
        if case let .continuation(cursor) = self { cursor } else { nil }
    }
}

struct ChatMessageWindow: Decodable, Equatable, Sendable {
    let items: [Message]
    let hasEarlier: Bool
    let hasLater: Bool
    let firstUnreadMessageID: String?
    let earlierCursor: String?
    let laterCursor: String?
    let unreadCursor: String?

    enum CodingKeys: String, CodingKey {
        case items
        case hasEarlier = "has_earlier"
        case hasLater = "has_later"
        case firstUnreadMessageID = "first_unread_message_id"
        case earlierCursor = "earlier_cursor"
        case laterCursor = "later_cursor"
        case unreadCursor = "unread_cursor"
    }

    init(items: [Message], hasEarlier: Bool, hasLater: Bool, firstUnreadMessageID: String?,
         earlierCursor: String? = nil, laterCursor: String? = nil, unreadCursor: String? = nil) {
        self.items = items
        self.hasEarlier = hasEarlier
        self.hasLater = hasLater
        self.firstUnreadMessageID = firstUnreadMessageID
        self.earlierCursor = earlierCursor
        self.laterCursor = laterCursor
        self.unreadCursor = unreadCursor
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        items = try values.decode([Message].self, forKey: .items)
        hasEarlier = try values.decode(Bool.self, forKey: .hasEarlier)
        hasLater = try values.decode(Bool.self, forKey: .hasLater)
        firstUnreadMessageID = try values.decodeIfPresent(String.self, forKey: .firstUnreadMessageID)
        earlierCursor = try values.decodeIfPresent(String.self, forKey: .earlierCursor)
        laterCursor = try values.decodeIfPresent(String.self, forKey: .laterCursor)
        unreadCursor = try values.decodeIfPresent(String.self, forKey: .unreadCursor)
        guard items.count <= 100, Set(items.map(\.id)).count == items.count,
              items.allSatisfy({ !$0.id.isEmpty && $0.id.utf8.count <= 256 }),
              firstUnreadMessageID.map({ !$0.isEmpty && $0.utf8.count <= 256 }) ?? true,
              [earlierCursor, laterCursor, unreadCursor].allSatisfy({ $0.map { !$0.isEmpty && $0.utf8.count <= 4096 } ?? true }),
              hasEarlier == (earlierCursor != nil), hasLater == (laterCursor != nil),
              firstUnreadMessageID == nil || unreadCursor == nil else {
            throw DecodingError.dataCorruptedError(forKey: .items, in: values, debugDescription: "Invalid message window")
        }
    }
}

struct MessageAudioPresentation: Equatable {
    let sha256: String
    var duration: Double?
    var waveform: AudioMessageWaveform?
}

struct ChatMessageWindowPresentation {
    static let maximumMessages = 100
    let destinationMessageID: String?
    var firstMessageID: String?
    var lastMessageID: String?
    var hasEarlier: Bool
    var hasLater: Bool
    var earlierCursor: String?
    var laterCursor: String?
    var latestCursor: String?
    var catchUpMessageID: String?
    var unreadCursor: String?
    var refreshAnchorMessageID: String?
}

struct ChatReadReceipts: Decodable, Equatable, Sendable {
    struct Receipt: Decodable, Equatable, Sendable {
        let member: MemberIdentity
        let throughMessageID: String
        enum CodingKeys: String, CodingKey {
            case member
            case throughMessageID = "through_message_id"
        }
    }
    let items: [Receipt]

    func readThroughIndex(member: MemberIdentity, in messages: [Message]) -> Int? {
        guard let receipt = items.first(where: { $0.member == member }) else { return nil }
        return messages.firstIndex { $0.id == receipt.throughMessageID }
    }
}

struct NotificationPreferences: Codable, Equatable, Sendable {
    let optional_notifications_enabled: Bool
}

struct NotificationUnreadCounts: Decodable, Equatable, Sendable, Hashable {
    let messages: Int
    let email: UInt64
    let activity: Int

    var emailBadgeCount: Int { Int(clamping: email) }
    var communicationCount: Int { messages + Int(min(email, UInt64(Int.max - messages))) }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        messages = try values.decode(Int.self, forKey: .messages)
        email = try values.decode(UInt64.self, forKey: .email)
        activity = try values.decode(Int.self, forKey: .activity)
        guard (0...1024).contains(messages), (0...1024).contains(activity),
              messages + activity <= 1024 else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid unread counts"))
        }
    }

    private enum CodingKeys: String, CodingKey { case messages, email, activity }
}

struct BasstokNotification: Codable, Equatable, Sendable, Identifiable, Hashable {
    let id: String
    let kind: NotificationKind
    let actor: MemberIdentity?
    let contentID: String?
    let commentID: String?
    let ownerAccountID: String?
    let targetChatID: String?
    let messageID: String?
    var email: EmailLocator? = nil
    var phoneTextID: String? = nil
    var phoneFaxID: String? = nil
    var website: WebsiteNotificationTarget? = nil
    let createdAt: String?
    var read: Bool
    let actorMember: Participant?
    let targetLabel: String
    let preview: String

    var chatID: ChatLocator? {
        guard let ownerAccountID, let targetChatID else { return nil }
        return ChatLocator(ownerAccountID: ownerAccountID, chatID: targetChatID)
    }

    var phoneTarget: PhoneNotificationTarget? {
        switch kind {
        case .phoneText: phoneTextID.map(PhoneNotificationTarget.text)
        case .phoneFax: phoneFaxID.map(PhoneNotificationTarget.fax)
        default: nil
        }
    }

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case actor
        case contentID = "content_id"
        case commentID = "comment_id"
        case ownerAccountID = "owner_account_id"
        case targetChatID = "chat_id"
        case messageID = "message_id"
        case email
        case phoneTextID = "phone_text_id", phoneFaxID = "phone_fax_id"
        case website
        case createdAt = "created_at"
        case read
        case actorMember = "actor_member"
        case targetLabel = "target_label"
        case preview
    }
}

extension BasstokNotification {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        kind = try fields.decode(NotificationKind.self, forKey: .kind)
        actor = try fields.decodeIfPresent(MemberIdentity.self, forKey: .actor)
        contentID = try fields.decodeIfPresent(String.self, forKey: .contentID)
        commentID = try fields.decodeIfPresent(String.self, forKey: .commentID)
        ownerAccountID = try fields.decodeIfPresent(String.self, forKey: .ownerAccountID)
        targetChatID = try fields.decodeIfPresent(String.self, forKey: .targetChatID)
        messageID = try fields.decodeIfPresent(String.self, forKey: .messageID)
        email = try fields.decodeIfPresent(EmailLocator.self, forKey: .email)
        phoneTextID = try fields.decodeIfPresent(String.self, forKey: .phoneTextID)
        phoneFaxID = try fields.decodeIfPresent(String.self, forKey: .phoneFaxID)
        website = try fields.decodeIfPresent(WebsiteNotificationTarget.self, forKey: .website)
        createdAt = try fields.decodeIfPresent(String.self, forKey: .createdAt)
        read = try fields.decode(Bool.self, forKey: .read)
        actorMember = try fields.decodeIfPresent(Participant.self, forKey: .actorMember)
        targetLabel = try fields.decode(String.self, forKey: .targetLabel)
        preview = try fields.decode(String.self, forKey: .preview)
        if kind == .linkedWebsite {
            let forbidden = try decoder.container(keyedBy: EmailNotificationForbiddenField.self)
            guard website?.isValid == true, !fields.contains(.email),
                  !EmailNotificationForbiddenField.allCases.contains(where: forbidden.contains) else { throw BasstokTransportError.invalidResponse }
        } else if kind == .email {
            let forbidden = try decoder.container(keyedBy: EmailNotificationForbiddenField.self)
            guard let email, email.sequence > 0,
                  [email.mailbox.accountID, email.mailbox.mailboxID, email.emailID].allSatisfy(ActivityPush.validReference),
                  !EmailNotificationForbiddenField.allCases.contains(where: forbidden.contains) else { throw BasstokTransportError.invalidResponse }
        } else if kind == .phoneText || kind == .phoneFax {
            let forbidden = try decoder.container(keyedBy: EmailNotificationForbiddenField.self)
            let allowed: EmailNotificationForbiddenField = kind == .phoneText ? .phoneTextID : .phoneFaxID
            guard phoneTarget?.isValid == true, !fields.contains(.email),
                  !EmailNotificationForbiddenField.allCases.contains(where: { $0 != allowed && forbidden.contains($0) }) else { throw BasstokTransportError.invalidResponse }
        } else if fields.contains(.email) || fields.contains(.phoneTextID) || fields.contains(.phoneFaxID) { throw BasstokTransportError.invalidResponse }
        guard kind == .linkedWebsite || website == nil else { throw BasstokTransportError.invalidResponse }
    }
}

struct StorySearchHit: Codable, Equatable, Sendable, Identifiable, Hashable {
    let contentID: String
    let commentID: String?
    let title: String
    let excerpt: String
    let labels: [Label]
    let systemLabels: [SystemLabel]
    let createdAt: String?

    var id: String { contentID }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        contentID = try values.decode(String.self, forKey: .contentID)
        commentID = try values.decodeIfPresent(String.self, forKey: .commentID)
        title = try values.decode(String.self, forKey: .title)
        excerpt = try values.decode(String.self, forKey: .excerpt)
        labels = try values.decode([Label].self, forKey: .labels)
        systemLabels = try values.decodeSystemLabels(
            forKey: .systemLabels,
            target: .content,
            required: false
        )
        createdAt = try values.decodeIfPresent(String.self, forKey: .createdAt)
    }

    enum CodingKeys: String, CodingKey {
        case contentID = "content_id"
        case commentID = "comment_id"
        case title
        case excerpt
        case labels
        case systemLabels = "system_labels"
        case createdAt = "created_at"
    }
}

struct AuthoredReply: Codable, Equatable, Sendable {
    let contentID: String
    let contentTitle: String
    let comment: Reply

    enum CodingKeys: String, CodingKey {
        case contentID = "content_id"
        case contentTitle = "content_title"
        case comment
    }
}

struct MemberConnectionPage: Codable, Equatable, Sendable {
    let items: [MemberConnection]
    let nextCursor: String?
    enum CodingKeys: String, CodingKey { case items; case nextCursor = "next_cursor" }
}

struct ResourcePage<Item: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    let items: [Item]
    let nextOffset: UInt64?

    enum CodingKeys: String, CodingKey {
        case items
        case nextOffset = "next_offset"
    }
}

enum ReactionKind: String, Codable, CaseIterable, Hashable, Sendable {
    case like = "Like", love = "Love", celebrate = "Celebrate", insightful = "Insightful"

    var emoji: String {
        switch self {
        case .like: "👍"
        case .love: "❤️"
        case .celebrate: "🎉"
        case .insightful: "💡"
        }
    }
}

struct ReactionSummary: Codable, Equatable, Hashable, Sendable {
    var likeCount: UInt64 = 0
    var loveCount: UInt64 = 0
    var celebrateCount: UInt64 = 0
    var insightfulCount: UInt64 = 0
    var totalCount: UInt64 = 0
    var memberReaction: ReactionKind? = nil

    enum CodingKeys: String, CodingKey {
        case likeCount = "like_count", loveCount = "love_count"
        case celebrateCount = "celebrate_count", insightfulCount = "insightful_count"
        case totalCount = "total_count", memberReaction = "member_reaction"
    }
    func count(_ kind: ReactionKind) -> UInt64 {
        switch kind {
        case .like: likeCount
        case .love: loveCount
        case .celebrate: celebrateCount
        case .insightful: insightfulCount
        }
    }

    var isValidForMessage: Bool {
        guard totalCount <= 32, ReactionKind.allCases.allSatisfy({ count($0) <= 32 }) else { return false }
        return totalCount == ReactionKind.allCases.reduce(UInt64(0)) { $0 + count($1) } &&
            (memberReaction.map { count($0) > 0 } ?? true)
    }
}

struct MessageReactionPerson: Codable, Equatable, Sendable, Identifiable {
    let member: MemberIdentity
    let kind: ReactionKind
    var attribution: String? = nil
    var id: MemberIdentity { member }

    enum CodingKeys: String, CodingKey { case member, kind, attribution }
}

struct StorySubscription: Decodable, Sendable {
    let subscribed: Bool
}

struct ReactionMutation: Encodable, Sendable { let kind: ReactionKind }

struct StoryCapabilities: Codable, Equatable, Sendable {
    let canComment: Bool
    let canEngage: Bool
    let canModerate: Bool

    enum CodingKeys: String, CodingKey {
        case canComment = "can_comment"
        case canEngage = "can_engage"
        case canModerate = "can_moderate"
    }
}

struct PasskeyOptions: Codable, Equatable, Sendable {
    let challenge: String
    let rp_id: String
    var user_handle: String?
    var display_name: String?
    var handle: String?
}

struct PasskeyResponse: Codable, Equatable, Sendable {
    let credential_id: String
    let client_data_json: String
    var attestation_object: String?
    var authenticator_data: String?
    var signature: String?
    var user_handle: String?
}

struct PasskeyOptionsRequest: Encodable, Sendable {
    let completion_token: String
    var recovery_token: String?
}

struct PasskeyCompletion: Encodable, Sendable {
    let challenge: String
    let response: PasskeyResponse
    let completion_token: String
}

struct SessionResponse: Codable, Equatable, Sendable {
    let session_token: String
    var origin: String?
}

struct PhoneRecoveryChallenge: Codable, Equatable, Sendable {
    let verification_id: String
    let expires_at: UInt64
}

struct PhoneRecoveryAccount: Codable, Equatable, Sendable, Identifiable {
    let account_id: String
    let hostname: String
    var id: String { account_id }

    static func preferred(in accounts: [Self], knownAccounts: [AccountLink]) -> Self? {
        for known in knownAccounts where known.destination == .account {
            if let account = accounts.first(where: {
                $0.account_id == known.accountID && "https://" + $0.hostname == known.origin
            }) { return account }
        }
        return accounts.first
    }
}

struct PhoneRecoveryAccounts: Codable, Equatable, Sendable {
    let accounts: [PhoneRecoveryAccount]
}

enum PasskeyPurpose: String, Sendable {
    case passkeys
    case signIn = "sign-in"
    case recovery
}

enum SessionEntryPurpose: Sendable {
    case join, signIn, founder, email
}

struct EnrollmentRequest: Codable, Equatable, Sendable {
    let completion_token: String
    var hostname: String?
    var phone_verification_id: String?
    var source_account_id: String? = nil
    var source_session_token: String? = nil
    var privacy: AccountCreationPrivacy? = nil
    var invitation_token: String? = nil
}

struct RecoveryEmailVerification: Encodable, Sendable {
    let email: String
    let activate_manager: Bool
}

struct MemberSafety: Codable, Equatable, Sendable {
    let requiredTermsVersion: String
    let acceptedTermsVersion: String?
    let blockedMembers: [MemberIdentity]
    let deletionRequestedAt: String?
    var recoveryEmail: String? = nil
    var recoveryEmailVerifiedAt: String? = nil
    var pendingInitialFounder: Bool? = nil
    var hasPasskey: Bool = false
    var canReadAdministration: Bool? = nil
    var canUseManagedPhone: Bool? = nil
    var canSetupBasstokEmail: Bool? = nil

    var hasSavedAccess: Bool { hasPasskey == true || recoveryEmailVerifiedAt != nil }

    enum CodingKeys: String, CodingKey {
        case requiredTermsVersion = "required_terms_version"
        case acceptedTermsVersion = "accepted_terms_version"
        case blockedMembers = "blocked_members"
        case deletionRequestedAt = "deletion_requested_at"
        case recoveryEmail = "recovery_email"
        case recoveryEmailVerifiedAt = "recovery_email_verified_at"
        case pendingInitialFounder = "pending_initial_founder"
        case hasPasskey = "has_passkey"
        case canReadAdministration = "can_read_administration"
        case canUseManagedPhone = "can_use_managed_phone"
        case canSetupBasstokEmail = "can_setup_basstok_email"
    }
}

enum SafetySubjectKind: String, Codable, Sendable {
    case content = "Content", comment = "Comment", member = "Member"
    case chat = "Chat", message = "Message"
}

enum SafetyReportReason: String, Codable, Hashable, Sendable {
    case spam = "Spam", harassment = "Harassment", hate = "Hate"
    case sexualContent = "SexualContent", violence = "Violence", other = "Other"
}

struct APIErrorEnvelope: Codable, Equatable, Sendable {
    let error: APIErrorPayload
}

struct APIErrorPayload: Codable, Equatable, Sendable {
    let code: String
    let message: String
    let retryable: Bool
}

struct AccountConnection: Codable, Equatable, Sendable {
    let baseURL: URL
    let accountID: String
    // Context identifies a tenant before its audience admits this client.
    // Keep restricted Account data absent until an authorized read succeeds.
    let account: Account?
}

// One closed public source, discovered at
// runtime. This value carries read identity, never membership or authority.
struct OfficialPostsSource: Codable, Hashable, Sendable {
    static let origin = URL(string: "https://basstok.com")!
    static let displayName = "Basstok Inc."
    let accountID: String
    var connection: AccountConnection {
        .init(baseURL: Self.origin, accountID: accountID, account: nil)
    }
}

enum StoryReadContext: Codable, Hashable, Sendable {
    case membership
    case officialPublic(OfficialPostsSource)

    var isMembership: Bool { self == .membership }
    var publicSource: OfficialPostsSource? {
        if case .officialPublic(let source) = self { return source }
        return nil
    }
    func origin(membership: URL?) -> URL? { publicSource == nil ? membership : OfficialPostsSource.origin }
}

struct OfficialPostsFollow: Decodable, Sendable {
    let owner: MemberIdentity
    let following: Bool
}

struct StoryDestination: Codable, Equatable, Sendable, Hashable {
    let contentID: String
    let commentID: String?
    var readContext: StoryReadContext = .membership

    var contentResource: StoryDestination {
        StoryDestination(
            contentID: contentID,
            commentID: nil,
            readContext: readContext
        )
    }
}

struct ChatDestination: Codable, Equatable, Sendable, Hashable {
    let chatID: ChatLocator
    let messageID: String?
    var chat: ChatLocator { chatID }
}

enum AppDeepLink: Equatable, Sendable {
    case content(StoryDestination)
    case chat(ChatDestination)
    case email(EmailLocator)
    case phone(PhoneNotificationTarget)
    case website(WebsiteNotificationTarget)
}

enum AppURLRoute: Equatable, Sendable {
    case destination(AppDeepLink)

    static func parse(_ url: URL) -> AppURLRoute? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "basstok"
        else { return nil }
        var values: [String: String] = [:]
        for item in components.queryItems ?? [] {
            guard let value = item.value, values[item.name] == nil else { return nil }
            values[item.name] = value
        }
        if components.host == "content" || components.path == "/content",
           let contentID = values["content_id"], !contentID.isEmpty {
            return .destination(.content(StoryDestination(
                contentID: contentID,
                commentID: values["comment_id"]?.nilIfEmpty
            )))
        }
        if components.host == "chat" || components.path == "/chat",
           let ownerAccountID = values["owner_account_id"], ActivityPush.validReference(ownerAccountID),
           let chatID = values["chat_id"], ActivityPush.validReference(chatID) {
            return .destination(.chat(ChatDestination(
                chatID: ChatLocator(ownerAccountID: ownerAccountID, chatID: chatID),
                messageID: values["message_id"]?.nilIfEmpty
            )))
        }
        return nil
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }

    var basstokDate: Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(self))
            ?? (try? Date.ISO8601FormatStyle().parse(self))
    }
}

extension Date {
    // Other days reuse the shared calendar/date helper.
    func basstokActivityRelativeText(relativeTo reference: Date = Date(), calendar: Calendar = .current,
                                     namedUnits: Bool = false) -> String {
        guard calendar.isDate(self, inSameDayAs: reference) else { return basstokRelativeText(relativeTo: reference, calendar: calendar) }
        let seconds = max(0, reference.timeIntervalSince(self))
        if seconds < 60 { return namedUnits ? localized("Just now") : "Just now" }
        if seconds < 3600 {
            let minutes = Int(seconds / 60)
            return namedUnits ? localized("{0} min ago", minutes.formatted(.number.locale(AppLocalization.locale))) : "\(minutes)m ago"
        }
        let hours = Int(seconds / 3600)
        return namedUnits ? localized("{0} hr ago", hours.formatted(.number.locale(AppLocalization.locale))) : "\(hours)h ago"
    }

    var basstokRelativeText: String {
        basstokRelativeText(relativeTo: Date())
    }


    func basstokRelativeText(relativeTo reference: Date = Date(), calendar: Calendar = .current,
                             locale: Locale = AppLocalization.locale) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: self),
                                           to: calendar.startOfDay(for: reference)).day
        if days == 0 { return localized("Today") }
        if days == 1 { return localized("Yesterday") }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        if let days, (2...6).contains(days) {
            formatter.setLocalizedDateFormatFromTemplate("EEEE")
        } else {
            formatter.setLocalizedDateFormatFromTemplate(
                calendar.isDate(self, equalTo: reference, toGranularity: .year) ? "MMMd" : "yMMMd")
        }
        return formatter.string(from: self)
    }
}

// No ownership or policy fields.
struct StoryTextEdit: Encodable, Sendable { let title: String; let body: String }
struct ReplyTextEdit: Encodable, Sendable { let body: String }

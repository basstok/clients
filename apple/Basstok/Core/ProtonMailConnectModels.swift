import Foundation


struct ProtonSourceAsset: Codable, Equatable, Sendable {
    let id: String
    let sha256: String
    var isValid: Bool { !id.isEmpty && id.utf8.count <= 128 && id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 } && protonDigest(sha256) }
}
struct ProtonPublicationKey: Codable, Equatable, Sendable {
    let sourceNamespace: String
    let source: ProtonSourceAsset
    let snapshotID: String
    enum CodingKeys: String, CodingKey { case sourceNamespace = "source_namespace", source, snapshotID = "snapshot_id" }
    var isValid: Bool { protonDigest(sourceNamespace) && source.isValid && protonDigest(snapshotID) }
}
struct ProtonPublicationReceipt: Codable, Equatable, Sendable {
    let key: ProtonPublicationKey
    let sourceSystem: String
    let sourceAccountID: String
    let catalog: ProtonSourceAsset
    let messages: UInt64
    let created: UInt64
    let alreadyCopied: UInt64
    enum CodingKeys: String, CodingKey { case key, sourceSystem = "source_system", sourceAccountID = "source_account_id", catalog, messages, created, alreadyCopied = "already_copied" }
    var isValid: Bool { key.isValid && sourceSystem == "proton-mail-export" && !sourceAccountID.isEmpty && sourceAccountID.utf8.count <= 512 && sourceAccountID.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [43, 45, 47, 61, 95].contains($0) }) && catalog.isValid && created <= messages && alreadyCopied == messages - created }
}
private func protonDigest(_ value: String) -> Bool {
    value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

enum ProtonConnectInput: Decodable, Equatable, Sendable {
    case username, password, totp, mailboxPassword, humanVerification(URL)
    enum CodingKeys: String, CodingKey { case type, url }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .type) {
        case "username": self = .username
        case "password": self = .password
        case "totp": self = .totp
        case "mailbox_password": self = .mailboxPassword
        case "human_verification":
            let raw = try values.decode(String.self, forKey: .url)
            guard raw.utf8.count <= 4096, let parts = URLComponents(string: raw), let url = parts.url,
                  parts.scheme == "https", parts.host == "verify.proton.me", parts.user == nil, parts.password == nil,
                  parts.port == nil || parts.port == 443, parts.path == "/", parts.fragment == nil,
                  raw.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { throw BasstokTransportError.invalidResponse }
            self = .humanVerification(url)
        default: throw BasstokTransportError.invalidResponse
        }
    }
}

enum ProtonCopyStage: String, Decodable, Equatable, Sendable { case downloading, preparing, uploading, publishing }
enum ProtonConnectPhase: Decodable, Equatable, Sendable {
    case waiting
    case queued(scheduleID: String, expiresAt: Date)
    case authenticationLost
    case pending(ProtonConnectInput, challengeID: String)
    case copying(ProtonCopyStage, percent: Int? = nil)
    case completed(ProtonPublicationReceipt)
    case failed
    case cancelled
    case unconfirmed(ProtonPublicationKey?)
    enum CodingKeys: String, CodingKey { case type, input, challengeID = "challenge_id", stage, percent, receipt, reason, scheduleID = "schedule_id", expiresAt = "expires_at" }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .type) {
        case "waiting": self = .waiting
        case "queued":
            let identifier = try values.decode(String.self, forKey: .scheduleID)
            let expiry = try values.decode(String.self, forKey: .expiresAt)
            guard UUID(uuidString: identifier)?.uuidString.lowercased() == identifier,
                  let date = ISO8601DateFormatter().date(from: expiry) else { throw BasstokTransportError.invalidResponse }
            self = .queued(scheduleID: identifier, expiresAt: date)
        case "authentication_lost": self = .authenticationLost
        case "pending_input":
            let identifier = try values.decode(String.self, forKey: .challengeID)
            guard protonDigest(identifier) else { throw BasstokTransportError.invalidResponse }
            self = .pending(try values.decode(ProtonConnectInput.self, forKey: .input), challengeID: identifier)
        case "copying":
            let stage = try values.decode(ProtonCopyStage.self, forKey: .stage)
            let percent = try values.decodeIfPresent(Int.self, forKey: .percent)
            if let percent, stage != .downloading || !(0...100).contains(percent) { throw BasstokTransportError.invalidResponse }
            self = .copying(stage, percent: percent)
        case "completed":
            let receipt = try values.decode(ProtonPublicationReceipt.self, forKey: .receipt)
            guard receipt.isValid else { throw BasstokTransportError.invalidResponse }
            self = .completed(receipt)
        case "failed": self = .failed
        case "cancelled": self = .cancelled
        case "unconfirmed":
            let key = try values.decodeIfPresent(ProtonPublicationKey.self, forKey: .receipt)
            guard key?.isValid ?? true else { throw BasstokTransportError.invalidResponse }
            self = .unconfirmed(key)
        default: throw BasstokTransportError.invalidResponse
        }
    }
    var terminal: Bool {
        switch self { case .completed, .failed, .authenticationLost, .cancelled, .unconfirmed: true; default: false }
    }
}
struct ProtonConnectStatus: Decodable, Equatable, Sendable {
    let attemptID: String
    let phase: ProtonConnectPhase
    enum CodingKeys: String, CodingKey { case attemptID = "attempt_id", phase }
    var isValid: Bool {
        guard protonDigest(attemptID) else { return false }
        switch phase {
        case let .queued(scheduleID, _):
            var parts = Array(attemptID.prefix(32))
            parts[12] = "4"
            guard let nibble = Int(String(parts[16]), radix: 16) else { return false }
            parts[16] = Array("89ab")[nibble & 3]
            let expected = [String(parts[0..<8]), String(parts[8..<12]), String(parts[12..<16]), String(parts[16..<20]), String(parts[20..<32])].joined(separator: "-")
            return expected == scheduleID
        case let .completed(receipt): return receipt.key.snapshotID == attemptID
        case let .unconfirmed(key): return key.map { $0.snapshotID == attemptID } ?? true
        default: return true
        }
    }
}

enum ProtonConnectAction: Encodable, Sendable {
    case begin, poll(String), challenge(attempt: String, challenge: String, value: String)
    case cancel(String)
    enum CodingKeys: String, CodingKey { case type, attemptID = "attempt_id", challengeID = "challenge_id", value, receipt }
    func encode(to encoder: Encoder) throws {
        var output = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .begin: try output.encode("begin", forKey: .type)
        case let .poll(attempt): try output.encode("poll", forKey: .type); try output.encode(attempt, forKey: .attemptID)
        case let .cancel(attempt): try output.encode("cancel", forKey: .type); try output.encode(attempt, forKey: .attemptID)
        case let .challenge(attempt, challenge, value):
            guard protonDigest(attempt), protonDigest(challenge), value.utf8.count <= 4096,
                  !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { throw BasstokTransportError.invalidResponse }
            try output.encode("challenge", forKey: .type); try output.encode(attempt, forKey: .attemptID)
            try output.encode(challenge, forKey: .challengeID); try output.encode(value, forKey: .value)

        }
    }
}


// One transient native interaction stays with its exact admitted owner/session.
// Recheck before every request, including Tasks deferred until after departure.
@MainActor
struct ProtonConnectAdmission {
    let mailbox: Mailbox
    private let fence: AppState.PresentationPublicationFence
    private let accessRevision: UInt64

    init?(state: AppState, mailbox: Mailbox) {
        guard state.isAuthenticated, mailbox.owner == state.currentMemberIdentity else { return nil }
        self.mailbox = mailbox
        fence = state.presentationPublicationFence()
        accessRevision = state.personalPresentation.mailbox.mailboxAccessRevision
    }
    func isCurrent(in state: AppState) -> Bool {
        mailbox.owner == state.currentMemberIdentity && state.canPublishPresentation(fence) &&
            accessRevision == state.personalPresentation.mailbox.mailboxAccessRevision
    }
    func request(_ action: ProtonConnectAction, state: AppState) async throws -> ProtonConnectStatus {
        guard isCurrent(in: state) else { throw CancellationError() }
        let result = try await state.personalPresentation.mailbox.protonConnect(mailbox: mailbox, action: action)
        guard isCurrent(in: state) else { throw CancellationError() }
        return result
    }
    func receipt(snapshotID: String, state: AppState) async throws -> ProtonPublicationReceipt {
        guard isCurrent(in: state) else { throw CancellationError() }
        let result = try await state.personalPresentation.mailbox.protonConnectReceipt(mailbox: mailbox, snapshotID: snapshotID)
        guard isCurrent(in: state) else { throw CancellationError() }
        return result
    }
}

// A current read of an existing
// DNS claim and private Mailbox, independent of Proton copy/forwarding state.
struct DomainMailState: Decodable, Sendable {
    enum Source: String, Decodable, Sendable { case proton, basstok, switching, unsupported }
    struct Address: Decodable, Identifiable, Sendable {
        let address: String
        let canReceive: Bool
        let outgoing: EmailSending.Sender?
        let recentReceivedAtMS: Int64?
        var id: String { address }
        enum CodingKeys: String, CodingKey {
            case address, outgoing, canReceive = "can_receive", recentReceivedAtMS = "recent_received_at_ms"
        }
    }
    let claimID: String
    let apex: String
    let generation: UInt64
    let mailboxID: String
    let sourceRevision: String
    let source: Source
    let receivingAvailable: Bool
    let canSwitch: Bool
    let pendingDNS: Bool
    let addresses: [Address]
    let mxPriority: UInt16?
    let publicMX: EmailDNSObservation.Status?
    enum CodingKeys: String, CodingKey {
        case apex, generation, source, addresses
        case claimID = "claim_id", mailboxID = "mailbox_id", sourceRevision = "source_revision"
        case receivingAvailable = "receiving_available", canSwitch = "can_switch", pendingDNS = "pending_dns"
        case mxPriority = "mx_priority", publicMX = "public_mx"
    }
    func validated(for claim: DNSClaim) throws -> Self {
        guard claimID == claim.id, apex == claim.apex, generation == claim.generation,
              apex != "basstok.com", !apex.hasSuffix(".basstok.com"), protonDigest(sourceRevision),
              addresses.count <= 32, Set(addresses.map(\.address)).count == addresses.count,
              addresses.allSatisfy({ newMessageEmailAddress($0.address) == $0.address && $0.address.hasSuffix("@" + apex) }),
              addresses.allSatisfy({ address in
                  address.outgoing.map { sender in
                      sender.address == address.address && ActivityPush.validReference(sender.connectionID) &&
                          (sender.method == .smtp ? sender.smtp.map { $0.sender == sender.address && $0.isValid } == true : sender.smtp == nil)
                  } ?? true
              }),
              !canSwitch || (receivingAvailable && !pendingDNS && (source == .proton || source == .switching))
        else { throw BasstokTransportError.invalidResponse }
        return self
    }
}

struct DomainMailSwitchInput: Encodable, Sendable {
    let generation: UInt64
    let sourceRevision: String
    let addresses: [String]
    enum CodingKeys: String, CodingKey { case generation, addresses, sourceRevision = "source_revision" }
}
enum DomainMailAction: Sendable {
    case read, check, switchIncoming(DomainMailSwitchInput)
}

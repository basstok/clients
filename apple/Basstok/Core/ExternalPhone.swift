import CoreGraphics
import CryptoKit
import Foundation
import Observation


enum PhoneOutgoingIdentity: Codable, Equatable, Sendable {
    enum Source: String, Codable, Sendable { case verifiedPersonal = "verified_personal", assigned, shared }
    case number(String, Source)
    case providerControlled

    private enum Keys: String, CodingKey { case type, number, source }
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        switch try values.decode(String.self, forKey: .type) {
        case "number":
            let number = try values.decode(String.self, forKey: .number)
            guard PhoneCall.validNumber(number) else { throw BasstokTransportError.invalidResponse }
            self = .number(number, try values.decode(Source.self, forKey: .source))
        case "provider_controlled": self = .providerControlled
        default: throw BasstokTransportError.invalidResponse
        }
    }
    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: Keys.self)
        switch self {
        case let .number(number, source):
            try values.encode("number", forKey: .type)
            try values.encode(number, forKey: .number)
            try values.encode(source, forKey: .source)
        case .providerControlled: try values.encode("provider_controlled", forKey: .type)
        }
    }
    var description: String {
        switch self {
        case let .number(number, source):
            switch source {
            case .verifiedPersonal: localized("Caller ID: Your number · {0}", PhoneCall.displayNumber(number))
            case .assigned: localized("Caller ID: Your Basstok number · {0}", PhoneCall.displayNumber(number))
            case .shared: localized("Caller ID: Basstok · {0}", PhoneCall.displayNumber(number))
            }
        case .providerControlled: localized("Basstok can’t confirm which number others see")
        }
    }
}

// This is local caller intent and the
// server's current capability; it is not a grant or a second phone identity.
enum PhoneCallerIDChoice: String, Codable, Equatable, Sendable {
    case basstok
    case verifiedPersonal = "verified_personal"
}

struct SponsoredCallerID: Decodable, Equatable, Sendable {
    struct Personal: Decodable, Equatable, Sendable {
        enum Status: String, Decodable, Equatable, Sendable {
            case verificationRequired = "verification_required"
            case available, unavailable
        }
        let number: String
        let status: Status
    }
    let basstokNumber: String
    let personal: Personal
    enum CodingKeys: String, CodingKey { case basstokNumber = "basstok_number", personal = "verified_personal" }
    var valid: Bool {
        PhoneCall.validNumber(basstokNumber) && PhoneCall.validNumber(personal.number) && basstokNumber != personal.number
    }
}

// Only a device-local preference. Bind the choice to the exact currently
// verified number instead of automatically transferring it to a replacement.
// Keychain stores the fingerprint, not a second copy of the phone number.
enum PhoneCallerIDPreference: Equatable, Sendable {
    case basstok
    case verifiedPersonal(String)

    static func fingerprint(_ number: String) -> String {
        SHA256.hash(data: Data(number.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func validFingerprint(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    var storedFingerprint: String? {
        if case let .verifiedPersonal(value) = self { return value }
        return nil
    }
}

enum PhoneCallerIDIntent: Equatable, Sendable {
    case automatic
    case selected(PhoneCallerIDChoice, number: String)
    case unavailable

    var choice: PhoneCallerIDChoice? {
        if case let .selected(choice, _) = self { return choice }
        return nil
    }

    func matches(_ preview: PhoneCallPreview) -> Bool {
        switch self {
        case .automatic:
            return preview.callerIDChoice == nil
        case let .selected(choice, number):
            return preview.route.managed && preview.callerIDChoice == choice &&
                preview.outgoingIdentity == .number(number, choice == .verifiedPersonal ? .verifiedPersonal : .shared)
        case .unavailable:
            return false
        }
    }
}

struct PhoneCallerIDSelection: Equatable, Sendable {
    let preference: PhoneCallerIDPreference?
    let capability: SponsoredCallerID?
    let current: Bool

    var intent: PhoneCallerIDIntent {
        switch preference {
        case .none: return .unavailable
        case .some(.basstok):
            guard let capability else { return .automatic }
            return current ? .selected(.basstok, number: capability.basstokNumber) : .unavailable
        case let .some(.verifiedPersonal(fingerprint)):
            guard current, let capability, capability.personal.status == .available,
                  fingerprint == PhoneCallerIDPreference.fingerprint(capability.personal.number)
            else { return .unavailable }
            return .selected(.verifiedPersonal, number: capability.personal.number)
        }
    }
}

enum PhoneCallingIdentity: Decodable, Equatable, Sendable {
    case selected(PhoneOutgoingIdentity), perCall, unavailable, callerIDChoice(SponsoredCallerID)

    private enum Keys: String, CodingKey { case type }
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        switch try values.decode(String.self, forKey: .type) {
        case "number", "provider_controlled": self = .selected(try PhoneOutgoingIdentity(from: decoder))
        case "per_call": self = .perCall
        case "unavailable": self = .unavailable
        case "caller_id_choice":
            let capability = try SponsoredCallerID(from: decoder)
            guard capability.valid else { throw BasstokTransportError.invalidResponse }
            self = .callerIDChoice(capability)
        default: throw BasstokTransportError.invalidResponse
        }
    }

    var summary: String {
        switch self {
        case let .selected(.number(number, _)): PhoneCall.displayNumber(number)
        case .selected(.providerControlled): localized("Number not confirmed")
        case .perCall: localized("Shown before calling")
        case .unavailable: localized("Not available yet")
        case .callerIDChoice: localized("Shown before calling")
        }
    }

    var explanation: String {
        switch self {
        case .selected(.number(_, .verifiedPersonal)):
            localized("Your verified number can be used as caller ID when the destination and phone service allow it. Check the outgoing number in Phone before calling.")
        case .selected(.number(_, .assigned)):
            localized("Your Basstok number is used for outgoing calls. Check its status for incoming calls.")
        case .selected(.number(_, .shared)):
            localized("This shared Basstok number is used for outgoing calls and may change. It is not a personal incoming number.")
        case .selected(.providerControlled):
            localized("Calls can still connect. Basstok can’t confirm which number others see; it isn’t necessarily your sign-in number.")
        case .perCall:
            localized("Caller ID depends on the destination and phone service. Your verified number is used only when allowed. Check the outgoing number in Phone before calling.")
        case .callerIDChoice:
            localized("Your verified number can be used as caller ID when the destination and phone service allow it. Check the outgoing number in Phone before calling.")
        case .unavailable: localized("Calling is temporarily unavailable")
        }
    }

    // Phone control does not route calls.
    static var existingNumberExplanation: String {
        localized("Incoming calls stay with your existing phone service. Use the iPhone Phone app for your mobile number. Verification does not port, forward or redirect calls to Basstok.")
    }
}


// The selected route is an advisory input, never a client-side grant.
enum PhoneCallSelection: Hashable, Sendable {
    case managed, privateLine(String), sharedLine(String)
    var isValid: Bool {
        switch self {
        case .managed: true
        case let .privateLine(id), let .sharedLine(id): UUID(uuidString: id) != nil
        }
    }
    var query: [URLQueryItem] {
        switch self {
        case .managed: []
        case let .privateLine(id): [.init(name: "line_id", value: id)]
        case let .sharedLine(id): [.init(name: "shared_line_id", value: id)]
        }
    }
}

struct SharedCallingLine: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let connectionID: String
    let address: String
    enum CodingKeys: String, CodingKey { case id, connectionID = "connection_id", address }
    var isValid: Bool {
        UUID(uuidString: id) != nil && PrivatePhoneLine.connection(connectionID) &&
            SIPMessageInput.validRecipient(address)
    }
}

struct SharedCallingState: Decodable, Sendable {
    let lines: [SharedCallingLine]
    let canManage: Bool
    let enterprise: Bool
    enum CodingKeys: String, CodingKey { case lines, canManage = "can_manage", enterprise }
    var isValid: Bool {
        lines.count <= 32 && lines.allSatisfy(\.isValid) && Set(lines.map(\.id)).count == lines.count
    }
}

// Same SIP credential declaration used by private lines and Chat fax/text.
// This type carries no owner, Member or Chat authority.
struct SharedCallingInput: Encodable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let registrar: String
    let username: String
    let password: String
    let port: UInt16
    let realm: String
    var description: String { "SharedCallingInput(redacted)" }
    var debugDescription: String { description }
}

enum SharedCallingAction: Sendable {
    case load
    case connect(lineID: String, SharedCallingInput)
    case remove(lineID: String)
    case reconnect(lineID: String)
}

struct PhoneCallPreview: Decodable, Equatable, Sendable {
    enum Trial: String, Decodable, Sendable { case eligible, active }

    enum Route: Decodable, Equatable, Sendable {
        case managed(String, assigned: Bool)
        case privateLine(String, connection: String)
        case sharedLine(String, connection: String)
        private enum Keys: String, CodingKey { case type, connection = "connection_id", line = "line_id", obsoleteChat = "chat_id" }
        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            let connection = try values.decode(String.self, forKey: .connection)
            guard !values.contains(.obsoleteChat), PrivatePhoneLine.connection(connection) else { throw BasstokTransportError.invalidResponse }
            switch try values.decode(String.self, forKey: .type) {
            case "managed_shared", "managed_number":
                guard !values.contains(.line) else { throw BasstokTransportError.invalidResponse }
                self = .managed(connection, assigned: try values.decode(String.self, forKey: .type) == "managed_number")
            case "private_line":
                let line = try values.decode(String.self, forKey: .line)
                guard UUID(uuidString: line) != nil else { throw BasstokTransportError.invalidResponse }
                self = .privateLine(line, connection: connection)
            case "shared_line":
                let line = try values.decode(String.self, forKey: .line)
                guard UUID(uuidString: line) != nil else { throw BasstokTransportError.invalidResponse }
                self = .sharedLine(line, connection: connection)
            default: throw BasstokTransportError.invalidResponse
            }
        }
        var lineID: String? { if case let .privateLine(line, _) = self { line } else { nil } }
        var sharedLineID: String? { if case let .sharedLine(line, _) = self { line } else { nil } }
        var selection: PhoneCallSelection {
            switch self {
            case .managed: .managed
            case let .privateLine(id, _): .privateLine(id)
            case let .sharedLine(id, _): .sharedLine(id)
            }
        }
        var managed: Bool { if case .managed = self { true } else { false } }
    }
    struct Rate: Decodable, Equatable, Sendable {
        let usdMicrosPerMinute: UInt64
        let connectionUSDMicros: UInt64
        let minimumSeconds: UInt32
        let incrementSeconds: UInt32
        enum CodingKeys: String, CodingKey {
            case usdMicrosPerMinute = "usd_micros_per_minute", connectionUSDMicros = "connection_usd_micros"
            case minimumSeconds = "minimum_seconds", incrementSeconds = "increment_seconds"
        }
    }
    enum Allowance: Decodable, Equatable, Sendable {
        struct PaidQuote: Equatable, Sendable {
            let includedSeconds: UInt64
            let prepaidAvailableUSDMicros: UInt64
        }

        case basstok(Rate, AccountUsage, maximumSeconds: UInt64, quote: PaidQuote? = nil)
        case provider
        private enum Keys: String, CodingKey {
            case type, currency, rate, usage, maximumSeconds = "maximum_connected_seconds"
            case includedSeconds = "included_voice_seconds", prepaidAvailable = "prepaid_available_usd_micros"
        }
        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            switch try values.decode(String.self, forKey: .type) {
            case "basstok":
                let rate = try values.decode(Rate.self, forKey: .rate)
                let maximum = try values.decode(UInt64.self, forKey: .maximumSeconds)
                guard try values.decode(String.self, forKey: .currency) == "USD",
                      rate.minimumSeconds > 0, rate.incrementSeconds > 0,
                      maximum <= PhoneCall.maximumDurationSeconds else {
                    throw BasstokTransportError.invalidResponse
                }
                let usage = try values.decode(AccountUsage.self, forKey: .usage)
                let quoted = values.contains(.includedSeconds) || values.contains(.prepaidAvailable)
                let wholeMinutes = rate.minimumSeconds == 60 && rate.incrementSeconds == 60 &&
                    rate.connectionUSDMicros == 0
                guard usage.current?.callingMinutesAvailable == nil || rate.usdMicrosPerMinute == 0 || wholeMinutes
                else {
                    throw BasstokTransportError.invalidResponse
                }
                let quote: PaidQuote?
                if quoted {
                    let included = try values.decode(UInt64.self, forKey: .includedSeconds)
                    let prepaid = try values.decode(UInt64.self, forKey: .prepaidAvailable)
                    guard wholeMinutes, included <= maximum,
                          maximum == 0 || rate.usdMicrosPerMinute > 0 else { throw BasstokTransportError.invalidResponse }
                    quote = .init(includedSeconds: included, prepaidAvailableUSDMicros: prepaid)
                } else {
                    if rate.usdMicrosPerMinute > 0, let available = usage.callingSecondsAvailable, maximum > available {
                        throw BasstokTransportError.invalidResponse
                    }
                    quote = nil
                }
                self = .basstok(rate, usage, maximumSeconds: maximum, quote: quote)
            case "provider":
                guard !values.contains(.includedSeconds), !values.contains(.prepaidAvailable)
                else { throw BasstokTransportError.invalidResponse }
                self = .provider
            default: throw BasstokTransportError.invalidResponse
            }
        }
        var available: Bool {
            switch self {
            case let .basstok(rate, usage, maximum, quote):
                rate.usdMicrosPerMinute > 0 && maximum > 0 &&
                    (quote != nil || !usage.reconciliationRequired && usage.current?.callingMinutesAvailable != 0)
            case .provider: true
            }
        }
        // Low balance is not the per-call time ceiling.
        var lowBalanceDescription: String? {
            guard case let .basstok(_, usage, maximum, nil) = self, maximum > 0,
                  !usage.reconciliationRequired, let minutes = usage.current?.callingMinutesAvailable,
                  minutes == 1 else { return nil }
            return localized("1 minute left")
        }
        var description: String {
            switch self {
            case let .basstok(_, usage, maximum, _):
                if usage.reconciliationRequired { localized("Calling allowance is being confirmed") }
                else if maximum == 0 { localized("Calling is unavailable") }
                else { usage.callingDescription ?? localized("Calling allowance is being confirmed") }
            case .provider: localized("Your phone service’s charges apply")
            }
        }
    }
    let previewID: String
    let number: String
    let route: Route
    let outgoingIdentity: PhoneOutgoingIdentity
    let allowance: Allowance
    let trial: Trial?
    // Captured from the exact request, never decoded from a supplier response.
    var callerIDChoice: PhoneCallerIDChoice? = nil
    enum CodingKeys: String, CodingKey {
        case previewID = "preview_id", number, route, outgoingIdentity = "outgoing_identity", allowance, trial
    }
    var available: Bool {
        if let trial { return trial == .active && valid }
        return allowance.available
    }
    var needsQuoteReview: Bool {
        if trial == .active { return true }
        if case .basstok(_, _, _, .some) = allowance { return true }
        return false
    }
    var valid: Bool {
        guard previewID.utf8.count == 64, previewID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              PhoneCall.validNumber(number) else { return false }
        if route.managed {
            guard case .basstok = allowance else { return false }
        } else {
            guard callerIDChoice == nil, case .providerControlled = outgoingIdentity, case .provider = allowance else { return false }
        }
        if let trial {
            guard case .managed(_, assigned: false) = route, case .number(_, .shared) = outgoingIdentity,
                  case let .basstok(rate, usage, maximum, nil) = allowance,
                  rate.usdMicrosPerMinute == 0, rate.connectionUSDMicros == 0,
                  rate.minimumSeconds == 1, rate.incrementSeconds == 1,
                  usage.callingSecondsAvailable == maximum, usage.callAllowanceAvailable == (maximum > 0),
                  (trial == .active) == (maximum > 0) else { return false }
        } else if case let .basstok(rate, usage, _, nil) = allowance,
                  usage.current?.callingMinutesAvailable != nil, rate.usdMicrosPerMinute == 0 {
            return false
        }
        if let callerIDChoice {
            guard case .number(_, let source) = outgoingIdentity,
                  source == (callerIDChoice == .verifiedPersonal ? .verifiedPersonal : .shared) else { return false }
        }
        return true
    }
}

extension BasstokAPIError {
    var isManagedCallDestinationNotIncluded: Bool { code == "managed_call_destination_not_included" }
    var isCallerIDUnavailable: Bool { status == 409 && code == "caller_id_unavailable" }

    static var callerIDUnavailable: BasstokAPIError {
        .init(status: 409, code: "caller_id_unavailable", message: "The selected caller ID is unavailable for this destination.",
            retryable: false, retryAfter: nil)
    }
}

@MainActor @Observable
final class PhoneCallPreviewRead {
    enum Phase { case idle, loading, ready(PhoneCallPreview), destinationNotIncluded(String), callerIDUnavailable(String), cancelled, failed }
    private(set) var phase: Phase = .idle
    private(set) var displayedValue: PhoneCallPreview?
    private var generation = UUID()
    private var requestedCallerID: PhoneCallerIDIntent?
    var value: PhoneCallPreview? { if case let .ready(value) = phase { value } else { nil } }

    func clear() { generation = UUID(); phase = .idle; displayedValue = nil; requestedCallerID = nil }
    func load(number: String?, selection: PhoneCallSelection, callerIDIntent: PhoneCallerIDIntent = .automatic,
              read: @MainActor @Sendable () async throws -> PhoneCallPreview) async {
        // A retired SwiftUI task can enter after its replacement has loaded.
        // It must not clear that replacement's preview or generation.
        guard !Task.isCancelled else { return }
        generation = UUID()
        if let displayedValue, displayedValue.number != number || displayedValue.route.selection != selection ||
            !callerIDIntent.matches(displayedValue) { self.displayedValue = nil }
        guard let number else { clear(); return }
        let generation = self.generation
        let retainedDenial = requestedCallerID == callerIDIntent && selection == .managed &&
            (destinationNotIncluded(number: number) || callerIDUnavailable(number: number))
        requestedCallerID = callerIDIntent
        if callerIDIntent == .unavailable {
            displayedValue = nil
            phase = .callerIDUnavailable(number)
            return
        }
        if !retainedDenial { phase = .loading }
        do {
            try await Task.sleep(for: .milliseconds(250))
            let value = try await read()
            try Task.checkCancellation()
            guard generation == self.generation else { return }
            guard value.valid, value.number == number, value.route.selection == selection,
                  callerIDIntent.matches(value) else {
                throw BasstokTransportError.invalidResponse
            }
            phase = .ready(value)
            displayedValue = value
        } catch {
            guard generation == self.generation else { return }
            if Task.isCancelled {
                if !retainedDenial { phase = .idle }
                return
            }
            if selection == .managed, (error as? BasstokAPIError)?.isManagedCallDestinationNotIncluded == true {
                displayedValue = nil
                phase = .destinationNotIncluded(number)
                return
            }
            if selection == .managed, (error as? BasstokAPIError)?.isCallerIDUnavailable == true {
                displayedValue = nil
                phase = .callerIDUnavailable(number)
                return
            }
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                if !retainedDenial { phase = .cancelled }
                return
            }
            if isTemporaryPhoneReadFailure(error) {
                if retainedDenial { return }
            } else { displayedValue = nil }
            phase = .failed
        }
    }

    func destinationNotIncluded(number: String) -> Bool {
        if case let .destinationNotIncluded(excluded) = phase { return excluded == number }
        return false
    }

    func callerIDUnavailable(number: String) -> Bool {
        if case let .callerIDUnavailable(unavailable) = phase { return unavailable == number }
        return false
    }
}


struct PrivatePhoneLine: Decodable, Identifiable, Sendable {
    struct Calling: Decodable, Sendable {
        let connectionID: String
        let address: String
        let receivingFaxes: Bool
        enum CodingKeys: String, CodingKey {
            case connectionID = "connection_id", address, receivingFaxes = "receiving_faxes"
        }
    }
    struct Texting: Decodable, Sendable {
        let connectionID: String
        let number: String
        let provider: String
        let receivedAt: String?
        enum CodingKeys: String, CodingKey {
            case connectionID = "connection_id", number, provider, receivedAt = "received_at"
        }
    }
    let id: String
    let owner: PhoneCallOwner
    let calling: Calling?
    let texting: Texting?
    var isValid: Bool {
        UUID(uuidString: id) != nil && owner.isPersonal &&
            (calling == nil || Self.connection(calling!.connectionID) && SIPMessageInput.validRecipient(calling!.address)) &&
            (texting == nil || Self.connection(texting!.connectionID) && PhoneCall.validNumber(texting!.number) &&
                ["telnyx", "aws"].contains(texting!.provider))
    }
    static func connection(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct PrivatePhoneFax: PhoneHistoryRecord {
    let id: String
    let owner: PhoneCallOwner
    let lineID: String?
    let createdAt: String
    let fax: MessageFax
    let document: Asset
    enum CodingKeys: String, CodingKey {
        case id, owner, lineID = "line_id", createdAt = "created_at", fax, document
    }
    var isValid: Bool {
        UUID(uuidString: id) != nil && owner.isPersonal && (lineID == nil || UUID(uuidString: lineID!) != nil) &&
            RecentPhoneCall.date(createdAt) != nil && (1...20).contains(fax.pages) &&
            (fax.direction == .incoming ? fax.status == .received : fax.status != .received) &&
            fax.from.utf8.count <= 512 && fax.to.utf8.count <= 512 &&
            !fax.from.isEmpty && !fax.to.isEmpty && document.mediaType == "application/pdf" &&
            document.name == "Fax.pdf" && document.size > 0 && document.size <= 16 * 1024 * 1024 + 65536 &&
            PrivatePhoneLine.connection(document.sha256)
    }

    func isValid(for owner: MemberIdentity) -> Bool { isValid && self.owner == .personal(memberID: owner.memberID) }
}

struct PrivatePhoneFaxSending: Decodable, Sendable {
    let available: Bool
    let senderNumbers: [String]
    let senderAddress: String?
    let connectionID: String?
    let assignedNumber: String?
    enum CodingKeys: String, CodingKey {
        case available, senderNumbers = "sender_numbers", senderAddress = "sender_address", connectionID = "connection_id"
        case assignedNumber = "assigned_number"
    }

    var senderIdentity: PrivatePhoneFaxSender? {
        if let senderAddress { return .connected(senderAddress) }
        if let assignedNumber { return .assigned(assignedNumber) }
        return senderNumbers.isEmpty ? nil : .shared(senderNumbers)
    }

    func isValid(for lineID: String?) -> Bool {
        guard senderNumbers.count <= 8, Set(senderNumbers).count == senderNumbers.count,
              senderNumbers.allSatisfy(PhoneCall.validNumber) else { return false }
        if lineID != nil {
            guard let connectionID, PrivatePhoneLine.connection(connectionID), let senderAddress,
                  SIPMessageInput.validRecipient(senderAddress), senderNumbers.isEmpty, assignedNumber == nil else { return false }
        } else if connectionID != nil || senderAddress != nil { return false }
        if let assignedNumber, senderNumbers != [assignedNumber] { return false }
        return !available || senderIdentity != nil
    }
}

// These are fax-source facts, never voice caller ID.
enum PrivatePhoneFaxSender: Equatable, Sendable {
    case shared([String]), assigned(String), connected(String), recorded(String)

    var addresses: [String] {
        switch self {
        case let .shared(numbers): numbers
        case let .assigned(address), let .connected(address), let .recorded(address): [address]
        }
    }

    var title: String {
        if case let .shared(numbers) = self, numbers.count > 1 { return localized("Possible sending numbers") }
        return localized("From")
    }

    var explanation: String {
        switch self {
        case let .shared(numbers) where numbers.count > 1:
            localized("Basstok selects a shared sending number when you send. Your recipient may see one of these numbers. They are not personal receiving numbers.")
        case .shared:
            localized("Your recipient may see this shared Basstok number. It may change and is not a personal receiving number.")
        case .assigned:
            localized("This is your assigned fax sending number. Your recipient’s device may show a different fax identifier.")
        case .connected:
            localized("This is your phone service’s sending address. The recipient may see a different fax identifier. Incoming fax setup is separate.")
        case .recorded:
            localized("This is the sender recorded for this fax. The recipient’s device may show a different identifier.")
        }
    }

    static func display(_ address: String) -> String {
        PhoneCall.displayNumber(address)
    }
}

struct PrivatePhoneFaxSubmission: Sendable {
    let id: String
    let lineID: String?
    let input: FaxSendInput
    let senderNumbers: [String]
    let senderAddress: String?

    var isValid: Bool {
        input.isValid && UUID(uuidString: id)?.uuidString.lowercased() == id &&
            lineID.map { UUID(uuidString: $0)?.uuidString.lowercased() == $0 } != false &&
            (lineID == nil) == (input.connectionID == nil) &&
            input.assignedNumber.map { senderAddress == nil && senderNumbers == [$0] } != false
    }

    var senderIdentity: PrivatePhoneFaxSender? {
        if let senderAddress { return .connected(senderAddress) }
        if let assigned = input.assignedNumber { return .assigned(assigned) }
        return senderNumbers.isEmpty ? nil : .shared(senderNumbers)
    }

    func matches(_ record: PrivatePhoneFax, owner: MemberIdentity) -> Bool {
        record.isValid(for: owner) && record.lineID == lineID && record.fax.direction == .outgoing &&
            record.fax.pages == input.pages.count && record.fax.to == input.recipient &&
            (senderAddress.map { record.fax.from == $0 } ?? senderNumbers.contains(record.fax.from))
    }
}

// Availability belongs to one exact owner/line read.
@MainActor @Observable
final class PrivatePhoneFaxSendingOptions {
    private(set) var lines: [PrivatePhoneLine] = []
    private(set) var busy = false
    private(set) var linesUnavailable = false
    private var scope: PrivatePhoneScope?
    private var lineID: String?
    private var selected: PrivatePhoneFaxSending?
    private var readSucceeded = false
    private var generation = UUID()

    func value(in current: PrivatePhoneScope?, lineID: String?) -> PrivatePhoneFaxSending? {
        guard let current, current == scope, self.lineID == lineID, !busy, readSucceeded else { return nil }
        return selected
    }

    func sender(in current: PrivatePhoneScope?, lineID: String?) -> PrivatePhoneFaxSender? {
        guard let current, current == scope, self.lineID == lineID else { return nil }
        return selected?.senderIdentity
    }

    func clear() {
        generation = UUID(); scope = nil; lineID = nil; selected = nil
        lines = []; busy = false; linesUnavailable = false; readSucceeded = false
    }

    func load(in current: PrivatePhoneScope, lineID: String?, stillCurrent: () -> Bool,
              readLines: () async throws -> [PrivatePhoneLine],
              readSending: () async throws -> PrivatePhoneFaxSending) async {
        guard stillCurrent() else { return }
        if scope != current || self.lineID != lineID { clear() }
        generation = UUID(); scope = current; self.lineID = lineID
        busy = true; linesUnavailable = false; readSucceeded = false
        let admitted = generation
        defer { if admitted == generation { busy = false } }
        do {
            let values = try await readLines()
            guard !Task.isCancelled, generation == admitted, stillCurrent() else { return }
            guard values.count <= 32, values.allSatisfy({ $0.isValid && $0.owner == .personal(memberID: current.owner.memberID) }),
                  Set(values.map(\.id)).count == values.count else { throw BasstokTransportError.invalidResponse }
            lines = values.filter { $0.calling != nil }
            if let lineID, !lines.contains(where: { $0.id == lineID }) { selected = nil }
        } catch {
            guard !Task.isCancelled, generation == admitted, stillCurrent() else { return }
            linesUnavailable = true
        }
        // A failed customer-line listing must not hide managed outgoing fax.
        do {
            let value = try await readSending()
            guard !Task.isCancelled, generation == admitted, stillCurrent() else { return }
            guard value.isValid(for: lineID) else { throw BasstokTransportError.invalidResponse }
            if let lineID {
                guard let calling = lines.first(where: { $0.id == lineID })?.calling,
                      calling.connectionID == value.connectionID, calling.address == value.senderAddress else {
                    throw BasstokTransportError.invalidResponse
                }
            }
            selected = value; readSucceeded = true
        } catch let error as BasstokAPIError where [401, 403, 404].contains(error.status) {
            if generation == admitted, stillCurrent() { selected = nil }
        } catch {}
    }
}

@MainActor @Observable
final class PrivatePhoneFaxDraft {
    private(set) var scope: PersonalPresentation.Scope?
    var lineID: String?
    var pages: [FaxPageInput] = []
    var cover: FaxCoverPage?
    var documentSubject = ""
    var transmissionPages: [FaxPageInput] { cover.map { [$0.page] + pages } ?? pages }
    var preparing = false
    var sending = false
    var status: String?
    var outcome: MessageFax?
    var operation: Task<Void, Never>?
    private(set) var submission: PrivatePhoneFaxSubmission?
    private(set) var generation = UUID()
    var attempted: Bool { submission != nil }
    var senderIdentity: PrivatePhoneFaxSender? {
        if let outcome { return .recorded(outcome.from) }
        return submission?.senderIdentity
    }

    func bind(scope: PersonalPresentation.Scope) {
        guard self.scope != scope else { return }
        clear(); self.scope = scope
    }
    func clear() {
        generation = UUID(); operation?.cancel(); operation = nil
        pages = []; cover = nil; documentSubject = ""; preparing = false; sending = false; submission = nil; outcome = nil; status = nil; lineID = nil; scope = nil
    }
    func begin(input: FaxSendInput, senderNumbers: [String], senderAddress: String? = nil) -> PrivatePhoneFaxSubmission? {
        guard scope != nil, !attempted, !preparing, !sending, input.isValid,
              (lineID == nil) == (input.connectionID == nil) else { return nil }
        let value = PrivatePhoneFaxSubmission(id: UUID().uuidString.lowercased(), lineID: lineID,
            input: input, senderNumbers: senderNumbers, senderAddress: senderAddress)
        submission = value; sending = true; status = nil
        return value
    }
}

extension BasstokAPI {
    func privatePhoneLines() async throws -> [PrivatePhoneLine] {
        let data = try await requestPhone("api/v1/phone-lines", maximumBytes: 65536)
        let values = try JSONDecoder().decode([PrivatePhoneLine].self, from: data)
        guard values.count <= 32, values.allSatisfy(\.isValid), Set(values.map(\.id)).count == values.count else {
            throw BasstokTransportError.invalidResponse
        }
        return values
    }

    func privatePhoneFaxes(owner: MemberIdentity, lineID: String? = nil, beforeSequence: UInt64 = 0,
                          limit: Int = 50) async throws -> PhoneHistoryPage<PrivatePhoneFax> {
        guard accountID == owner.accountID, (1...100).contains(limit),
              lineID.map({ UUID(uuidString: $0)?.uuidString.lowercased() == $0 }) != false else {
            throw BasstokTransportError.invalidResponse
        }
        let path = lineID.map { "api/v1/phone-lines/\($0)/faxes" } ?? "api/v1/phone-faxes"
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if beforeSequence != 0 { query.append(.init(name: "before_sequence", value: String(beforeSequence))) }
        let data = try await requestPhone(path, query: query, maximumBytes: 512 * 1024)
        let page: PhoneHistoryPage<PrivatePhoneFax>
        do { page = try JSONDecoder().decode(PhoneHistoryPage<PrivatePhoneFax>.self, from: data) }
        catch { throw BasstokTransportError.invalidResponse }
        guard page.isValid(beforeSequence: beforeSequence, limit: limit),
              page.items.allSatisfy({ $0.isValid(for: owner) && (lineID == nil || $0.lineID == lineID) }),
              Set(page.items.map(\.id)).count == page.items.count else {
            throw BasstokTransportError.invalidResponse
        }
        return page
    }

    func privatePhoneFax(id: String, owner: MemberIdentity) async throws -> PrivatePhoneFax {
        guard accountID == owner.accountID, UUID(uuidString: id)?.uuidString.lowercased() == id else {
            throw BasstokTransportError.invalidResponse
        }
        let data = try await requestPhone("api/v1/phone-faxes/\(id)", maximumBytes: 65536)
        let value = try JSONDecoder().decode(PrivatePhoneFax.self, from: data)
        guard value.isValid, value.id == id, value.owner == .personal(memberID: owner.memberID) else {
            throw BasstokTransportError.invalidResponse
        }
        return value
    }

    func privatePhoneFaxSending(lineID: String?) async throws -> PrivatePhoneFaxSending {
        if let lineID, UUID(uuidString: lineID) == nil { throw BasstokTransportError.invalidResponse }
        let path = lineID.map { "api/v1/phone-lines/\($0)/fax-sending" } ?? "api/v1/phone-faxes/sending"
        let data = try await requestPhone(path, maximumBytes: 8192)
        let value = try JSONDecoder().decode(PrivatePhoneFaxSending.self, from: data)
        guard value.isValid(for: lineID) else { throw BasstokTransportError.invalidResponse }
        return value
    }

    func privatePhoneFaxRequest(_ submission: PrivatePhoneFaxSubmission, owner: MemberIdentity) async throws -> PrivatePhoneFax? {
        guard accountID == owner.accountID, submission.isValid else {
            throw BasstokTransportError.invalidResponse
        }
        let path = submission.lineID.map { "api/v1/phone-lines/\($0)/faxes" } ?? "api/v1/phone-faxes"
        let data: Data
        do { data = try await requestPhone(path + "/requests/" + submission.id, maximumBytes: 65536) }
        catch let error as BasstokAPIError where error.status == 404 { return nil }
        let value = try JSONDecoder().decode(PrivatePhoneFax.self, from: data)
        guard submission.matches(value, owner: owner) else { throw BasstokTransportError.invalidResponse }
        return value
    }

    func sendPrivatePhoneFax(_ submission: PrivatePhoneFaxSubmission, owner: MemberIdentity) async throws -> PrivatePhoneFax {
        guard accountID == owner.accountID, submission.isValid else { throw BasstokTransportError.invalidResponse }
        let path = submission.lineID.map { "api/v1/phone-lines/\($0)/faxes" } ?? "api/v1/phone-faxes"
        let body = try JSONEncoder().encode(submission.input)
        let data = try await requestPhone(path, method: "POST", body: body, idempotencyKey: submission.id,
            timeout: 22 * 60, maximumBytes: 65536)
        let value = try JSONDecoder().decode(PrivatePhoneFax.self, from: data)
        guard submission.matches(value, owner: owner) else {
            throw BasstokTransportError.invalidResponse
        }
        return value
    }

    func privatePhoneFaxDocument(_ fax: PrivatePhoneFax, owner: MemberIdentity) async throws -> Data {
        guard accountID == owner.accountID, fax.isValid, fax.owner == .personal(memberID: owner.memberID) else {
            throw BasstokTransportError.invalidResponse
        }
        let data = try await requestPhone("api/v1/phone-faxes/\(fax.id)/document", maximumBytes: 16 * 1024 * 1024 + 65536)
        guard UInt64(data.count) == fax.document.size, data.starts(with: Data("%PDF-".utf8)),
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == fax.document.sha256 else {
            throw BasstokTransportError.invalidResponse
        }
        return data
    }
}

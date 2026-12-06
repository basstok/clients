import Foundation
import Observation
import Contacts
import ImageIO
import UniformTypeIdentifiers
import CryptoKit
import SwiftUI

struct SavedContactName: Codable, Equatable, Sendable {
    var prefix: String?, given: String?, middle: String?, family: String?, suffix: String?, nickname: String?
    var phoneticGiven: String?, phoneticMiddle: String?, phoneticFamily: String?, previousFamily: String?
    private enum CodingKeys: String, CodingKey {
        case prefix, given, middle, family, suffix, nickname
        case phoneticGiven = "phonetic_given", phoneticMiddle = "phonetic_middle", phoneticFamily = "phonetic_family", previousFamily = "previous_family"
    }
}

struct SavedContactOrganization: Codable, Equatable, Sendable {
    var name: String?, title: String?, department: String?, phoneticName: String?
    private enum CodingKeys: String, CodingKey { case name, title, department, phoneticName = "phonetic_name" }
}

struct SavedContactChannel: Codable, Equatable, Sendable { var label: String; var value: String }
struct SavedContactRelation: Codable, Equatable, Sendable { let label: String; let name: String }
struct SavedContactPostalAddress: Codable, Equatable, Sendable {
    var label: String, street: String, city: String, region: String, postalCode: String, country: String
    var countryCode: String, sublocality: String, subregion: String
    private enum CodingKeys: String, CodingKey {
        case label, street, city, region, country, sublocality, subregion
        case postalCode = "postal_code", countryCode = "country_code"
    }
}

enum ContactCalendar: String, Codable, Sendable {
    case unspecified, gregorian, buddhist, chinese, coptic, ethiopic, hebrew, iso8601, indian, islamic, japanese, persian
    case ethiopicAlem = "ethiopic_alem", islamicCivil = "islamic_civil", republicOfChina = "republic_of_china"
    case islamicTabular = "islamic_tabular", islamicUmmAlQura = "islamic_umm_al_qura"

    init(_ identifier: Calendar.Identifier?) throws {
        guard let identifier else { self = .unspecified; return }
        switch identifier {
        case .gregorian: self = .gregorian
        case .buddhist: self = .buddhist
        case .chinese: self = .chinese
        case .coptic: self = .coptic
        case .ethiopicAmeteMihret: self = .ethiopic
        case .ethiopicAmeteAlem: self = .ethiopicAlem
        case .hebrew: self = .hebrew
        case .iso8601: self = .iso8601
        case .indian: self = .indian
        case .islamic: self = .islamic
        case .islamicCivil: self = .islamicCivil
        case .japanese: self = .japanese
        case .persian: self = .persian
        case .republicOfChina: self = .republicOfChina
        case .islamicTabular: self = .islamicTabular
        case .islamicUmmAlQura: self = .islamicUmmAlQura
        @unknown default: throw PickedPrivateContactError.unsupportedCalendar
        }
    }
}

struct SavedContactDate: Codable, Equatable, Sendable {
    let calendar: ContactCalendar
    let era: Int?, year: Int?, month: Int?, day: Int?
    let leapMonth: Bool?
    private enum CodingKeys: String, CodingKey { case calendar, era, year, month, day, leapMonth = "leap_month" }
    init(_ components: DateComponents) throws {
        calendar = try ContactCalendar(components.calendar?.identifier)
        era = components.era; year = components.year; month = components.month; day = components.day
        leapMonth = components.isLeapMonth
    }
}
struct SavedContactLabeledDate: Codable, Equatable, Sendable { let label: String; let value: SavedContactDate }
struct SavedContactSocialAddress: Codable, Equatable, Sendable {
    let label: String, service: String, username: String, userIdentifier: String, url: String
    private enum CodingKeys: String, CodingKey { case label, service, username, url, userIdentifier = "user_identifier" }
}
struct SavedContactInstantAddress: Codable, Equatable, Sendable { let label: String; let service: String; let username: String }

enum SavedContactPhoto: Codable, Equatable, Sendable {
    case none, asset(CanonicalReference)
    private enum CodingKeys: String, CodingKey { case type, asset }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .type) {
        case "none": self = .none
        case "asset":
            let reference = try values.decode(CanonicalReference.self, forKey: .asset)
            guard UUID(uuidString: reference.id) != nil else { throw BasstokTransportError.invalidResponse }
            self = .asset(reference)
        default: throw BasstokTransportError.invalidResponse
        }
    }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none: try values.encode("none", forKey: .type)
        case .asset(let reference): try values.encode("asset", forKey: .type); try values.encode(reference, forKey: .asset)
        }
    }
}

struct SavedContactDetails: Codable, Equatable, Sendable {
    var name: SavedContactName?
    var organization: SavedContactOrganization?
    var phones: [SavedContactChannel]?, emails: [SavedContactChannel]?, urls: [SavedContactChannel]?
    var postalAddresses: [SavedContactPostalAddress]?
    var birthday: SavedContactDate?, alternateBirthday: SavedContactDate?
    var dates: [SavedContactLabeledDate]?
    var socialAddresses: [SavedContactSocialAddress]?, instantAddresses: [SavedContactInstantAddress]?
    var relations: [SavedContactRelation]?
    var photo: SavedContactPhoto?
    private enum CodingKeys: String, CodingKey {
        case name, organization, phones, emails, urls, birthday, dates, relations, photo
        case postalAddresses = "postal_addresses", alternateBirthday = "alternate_birthday"
        case socialAddresses = "social_addresses", instantAddresses = "instant_addresses"
    }

    var displayName: String? {
        let parts = [name?.prefix, name?.given, name?.middle, name?.family, name?.suffix].compactMap { $0 }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: " ")
        return [parts, name?.nickname, organization?.name].compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    // Only supplied organization/person facts
    // select this presentation; unknown names and endpoints are not classified.
    var avatarFallback: AvatarFallback {
        let hasPersonName = [name?.prefix, name?.given, name?.middle, name?.family, name?.suffix, name?.nickname,
            name?.phoneticGiven, name?.phoneticMiddle, name?.phoneticFamily, name?.previousFamily]
            .contains { $0?.contains(where: \.isLetter) == true }
        return hasPersonName ? .illustrated : .initials
    }

    // This computes only the expected response for an ambiguous capture. It
    // never writes or decides canonical state; the Engine owns enrichment.
    func confirmsEnrichment(of supplied: Self, retaining previous: Self?) -> Bool {
        guard let old = previous else { return self == supplied }
        func retained(_ known: String?, _ new: String?) -> String? {
            if let known, !known.isEmpty { return known }
            return new ?? known
        }
        func union<T: Equatable>(_ known: [T]?, _ new: [T]?) -> [T]? {
            guard let new else { return known }
            var result = known ?? []
            for value in new where !result.contains(value) { result.append(value) }
            return result
        }
        var expected = old
        if old.name != nil || supplied.name != nil {
            let k = old.name, n = supplied.name
            expected.name = .init(prefix: retained(k?.prefix, n?.prefix), given: retained(k?.given, n?.given),
                middle: retained(k?.middle, n?.middle), family: retained(k?.family, n?.family),
                suffix: retained(k?.suffix, n?.suffix), nickname: retained(k?.nickname, n?.nickname),
                phoneticGiven: retained(k?.phoneticGiven, n?.phoneticGiven), phoneticMiddle: retained(k?.phoneticMiddle, n?.phoneticMiddle),
                phoneticFamily: retained(k?.phoneticFamily, n?.phoneticFamily), previousFamily: retained(k?.previousFamily, n?.previousFamily))
        }
        if old.organization != nil || supplied.organization != nil {
            let k = old.organization, n = supplied.organization
            expected.organization = .init(name: retained(k?.name, n?.name), title: retained(k?.title, n?.title),
                department: retained(k?.department, n?.department), phoneticName: retained(k?.phoneticName, n?.phoneticName))
        }
        expected.phones = union(old.phones, supplied.phones); expected.emails = union(old.emails, supplied.emails)
        expected.urls = union(old.urls, supplied.urls); expected.postalAddresses = union(old.postalAddresses, supplied.postalAddresses)
        expected.dates = union(old.dates, supplied.dates); expected.socialAddresses = union(old.socialAddresses, supplied.socialAddresses)
        expected.instantAddresses = union(old.instantAddresses, supplied.instantAddresses); expected.relations = union(old.relations, supplied.relations)
        expected.birthday = old.birthday ?? supplied.birthday; expected.alternateBirthday = old.alternateBirthday ?? supplied.alternateBirthday
        expected.photo = old.photo ?? supplied.photo
        return self == expected
    }

    func validate() throws {
        let encoded = try JSONEncoder().encode(self)
        guard encoded.count <= 32 * 1024, let fields = try JSONSerialization.jsonObject(with: encoded) as? [String: Any], !fields.isEmpty else {
            throw PickedPrivateContactError.oversize
        }
        func check(_ value: Any) throws {
            if let text = value as? String {
                guard text.utf8.count <= 4096, !text.unicodeScalars.contains(where: {
                    ($0.value < 32 && ![9, 10, 13].contains($0.value)) || $0.value == 127
                }) else { throw PickedPrivateContactError.oversize }
            } else if let array = value as? [Any] {
                guard array.count <= 64 else { throw PickedPrivateContactError.oversize }
                for field in array { try check(field) }
            } else if let object = value as? [String: Any] {
                for field in object.values { try check(field) }
            }
        }
        try check(fields)
        if case .asset(let reference)? = photo, UUID(uuidString: reference.id) == nil { throw BasstokTransportError.invalidResponse }
        let parts = [name?.prefix, name?.given, name?.middle, name?.family, name?.suffix].compactMap { $0 }.filter { !$0.isEmpty }
        let display = parts.isEmpty ? name?.nickname ?? organization?.name ?? "" : parts.joined(separator: " ")
        guard display.utf8.count <= 512 else { throw PickedPrivateContactError.oversize }
        for date in [birthday, alternateBirthday].compactMap({ $0 }) + (dates ?? []).map(\.value) {
            guard date.year != nil || date.month != nil || date.day != nil,
                  date.era.map({ (0...1000).contains($0) }) ?? true,
                  date.year.map({ (1...999999).contains($0) }) ?? true,
                  date.month.map({ (1...13).contains($0) }) ?? true,
                  date.day.map({ (1...31).contains($0) }) ?? true else { throw PickedPrivateContactError.unsupportedDate }
        }
    }
}

struct SavedContactSource: Codable, Equatable, Sendable {
    let sourceID: String
    let recordID: String
    private enum CodingKeys: String, CodingKey { case sourceID = "source_id", recordID = "record_id" }
    var isValid: Bool {
        UUID(uuidString: sourceID)?.uuidString.lowercased() == sourceID && recordID.utf8.count == 64 &&
            recordID.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

func savedContactCreationID(_ owner: MemberIdentity, source: SavedContactSource) -> String {
    let value = "basstok.saved-contact.source.v1\n" + owner.accountID + "\n" + owner.memberID + "\n" + source.sourceID + "\n" + source.recordID
    return SHA256.hash(data: Data(value.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
}

struct SavedPrivateContact: Codable, Equatable, Sendable {
    let id: String
    let details: SavedContactDetails
    var source: SavedContactSource? = nil
    var selectionSource: SavedContactSource? = nil
    var lastPhoneSelection: SavedContactPhoneSelection? = nil
    var effectiveSource: SavedContactSource? { selectionSource ?? source }
    private enum CodingKeys: String, CodingKey { case id, details, source, selectionSource = "selection_source", lastPhoneSelection = "last_phone_selection" }
    var isValid: Bool { id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } &&
        (try? details.validate()) != nil && (source?.isValid ?? true) &&
        (selectionSource.map { $0.isValid && $0 != source } ?? true) && (lastPhoneSelection?.isValid ?? true) }
}

enum PrivateContactPickerPurpose: String, Codable, Equatable, Sendable { case phoneSelection = "phone_selection" }
struct SavedContactCapturePurpose: Codable, Equatable, Sendable {
    let type: PrivateContactPickerPurpose
    let requestID: String
    private enum CodingKeys: String, CodingKey { case type, requestID = "request_id" }
    var isValid: Bool { UUID(uuidString: requestID)?.uuidString.lowercased() == requestID }
}
struct SavedContactPhoneSelection: Codable, Equatable, Sendable {
    let requestID: String
    let requestFingerprint: String
    let phone: String
    let occurredAtMS: Int64
    private enum CodingKeys: String, CodingKey {
        case requestID = "request_id", requestFingerprint = "request_fingerprint", phone, occurredAtMS = "occurred_at_ms"
    }
    var isValid: Bool {
        SavedContactCapturePurpose(type: .phoneSelection, requestID: requestID).isValid &&
            requestFingerprint.utf8.count == 64 && requestFingerprint.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } &&
            !phone.isEmpty && (try? SavedContactDetails(phones: [.init(label: "", value: phone)]).validate()) != nil &&
            occurredAtMS > 0 && occurredAtMS <= 253402300799999
    }
}
struct SavedPrivateContactResult: Codable, Equatable, Sendable { let revision: UInt64; let contact: SavedPrivateContact }


// Empty items with a continuation is an incomplete scan, not a no-match result.
struct SavedPrivateContactPage: Decodable, Sendable {
    let revision: UInt64
    let items: [SavedPrivateContact]
    let nextCursor: String?
    private enum CodingKeys: String, CodingKey { case revision, items, nextCursor = "next_cursor" }
    init(from decoder: Decoder) throws {
        try contactKeys(decoder, required: ["revision", "items"], optional: ["next_cursor"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        revision = try values.decode(UInt64.self, forKey: .revision)
        items = try values.decode([SavedPrivateContact].self, forKey: .items)
        nextCursor = try values.decodeIfPresent(String.self, forKey: .nextCursor)
        if values.contains(.nextCursor), try values.decodeNil(forKey: .nextCursor) { throw BasstokTransportError.invalidResponse }
        guard items.count <= 20, items.allSatisfy(\.isValid), Set(items.map(\.id)).count == items.count,
              nextCursor.map({ !$0.isEmpty && $0.utf8.count <= 4096 }) ?? true else { throw BasstokTransportError.invalidResponse }
    }
}

enum PickedPrivateContactError: LocalizedError {
    case oversize, unsupportedCalendar, unsupportedDate
    var errorDescription: String? {
        switch self {
        case .oversize: "This contact has details that are too large to save. Nothing was saved."
        case .unsupportedCalendar, .unsupportedDate: "This contact has an unsupported date. Nothing was saved."
        }
    }
}

struct PickedContactImage: Equatable, Sendable {
    let data: Data
    let mediaType: String
}

// A deliberate, unsaved photo edit belongs to the exact record's editor.
// Picker enrichment continues to preserve an already accepted photo.
enum SavedContactPhotoChange: Equatable, Sendable {
    case unchanged, replace(PickedContactImage), remove
}

enum ContactLabelKind {
    case phone, email, website, address
    var choices: [String] {
        switch self {
        case .phone: [CNLabelPhoneNumberMobile, CNLabelHome, CNLabelWork,
            CNLabelPhoneNumberHomeFax, CNLabelPhoneNumberWorkFax, CNLabelPhoneNumberOtherFax, CNLabelOther]
        case .website: [CNLabelURLAddressHomePage, CNLabelHome, CNLabelWork, CNLabelOther]
        case .email, .address: [CNLabelHome, CNLabelWork, CNLabelOther]
        }
    }
    var defaultLabel: String { choices[0] }
    func defaulting(_ label: String) -> String {
        label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? defaultLabel : label
    }
}

extension SavedContactDetails {
    // Editing supplies the same ordinary defaults as Contacts. Explicit and
    // custom labels are retained verbatim; opening the editor is not a write.
    var withEditingLabelDefaults: Self {
        var result = self
        result.phones = phones?.map { .init(label: ContactLabelKind.phone.defaulting($0.label), value: $0.value) }
        result.emails = emails?.map { .init(label: ContactLabelKind.email.defaulting($0.label), value: $0.value) }
        result.urls = urls?.map { .init(label: ContactLabelKind.website.defaulting($0.label), value: $0.value) }
        result.postalAddresses = postalAddresses?.map {
            var address = $0; address.label = ContactLabelKind.address.defaulting(address.label); return address
        }
        return result
    }
}

enum PickedContactPhotoIssue: Equatable, Sendable {
    case missingProvidedBytes, unsupported, tooLarge, saveFailed
}

enum PickedContactPhoto: Equatable, Sendable {
    case unavailable, none, image(PickedContactImage), unusable(PickedContactPhotoIssue)
    static func supplied(_ data: Data) -> Self {
        guard !data.isEmpty, data.count <= 8 * 1024 * 1024 else { return .unusable(.tooLarge) }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) == 1,
              let identifier = CGImageSourceGetType(source), let mime = UTType(identifier as String)?.preferredMIMEType,
              mime.hasPrefix("image/"),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 8192, height <= 8192, width * height <= 16_000_000 else { return .unusable(.unsupported) }
        return .image(.init(data: data, mediaType: mime))
    }
}

enum PickedContactPhotoSaveStatus: Equatable, Sendable { case notSupplied, saved, notSaved(PickedContactPhotoIssue), unconfirmed }
struct PickedPrivateContactSaveResult: Sendable {
    let saved: SavedPrivateContactResult
    let photo: PickedContactPhotoSaveStatus
}

struct PrivateContactPickerContext: Equatable {
    let id = UUID()
    let scope: PersonalPresentation.Scope
    let originatingTab: AppTab
    let purpose: PrivateContactPickerPurpose?
    var authorization: AppState.PresentationPublicationFence { scope.read.publication }
    var capturePurpose: SavedContactCapturePurpose? { purpose.map { .init(type: $0, requestID: id.uuidString.lowercased()) } }
}

// A supplied endpoint selects a private book
// record for enrichment; it never establishes an OS source or Member identity.
struct SavedContactSelection: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case phone, email }
    let kind: Kind
    let value: String
    func isPresent(in details: SavedContactDetails) -> Bool {
        guard !value.isEmpty else { return false }
        let channels = kind == .phone ? details.phones : details.emails
        return channels?.contains { $0.value == value } == true
    }
}

struct SavedContactPickerSelection: Equatable {
    let reference: SavedContactReference
    let selection: SavedContactSelection
    let displayName: String?
}

@MainActor @Observable
final class PrivateContactPickerPresentation {
    enum Status: Equatable { case idle, saving, saved, failed, mappingFailed(String), photoFailed(PickedContactPhotoIssue), photoUnconfirmed }
    private(set) var context: PrivateContactPickerContext?
    private(set) var status = Status.idle
    private var operation: Task<Void, Never>?
    private var operationID: UUID?
    private struct SavedResult {
        let value: SavedContactPickerSelection
        let context: PrivateContactPickerContext
        let originatingTab: AppTab
    }
    private var savedResult: SavedResult?

    // A picker result, never an endpoint lookup. Stale authority and a changed
    // selected endpoint cannot expose the saved record to another task.
    func savedSelection(matching selection: SavedContactSelection, state: AppState) -> SavedContactPickerSelection? {
        guard let saved = savedResult else { return nil }
        guard context == saved.context, state.privateContacts.isCurrentPrivateContactPicker(saved.context),
              saved.value.reference.owner == state.currentMemberIdentity, saved.originatingTab == state.selectedTab else {
            clear(); return nil
        }
        return saved.value.selection == selection ? saved.value : nil
    }

    func begin(state: AppState, purpose: PrivateContactPickerPurpose? = nil) -> PrivateContactPickerContext? {
        clear()
        guard let captured = state.privateContacts.capturePrivateContactPicker(purpose: purpose) else { return nil }
        context = captured; status = .idle
        return captured
    }
    func clear() {
        context = nil; status = .idle; savedResult = nil
        operation?.cancel(); operation = nil; operationID = nil
    }
    func selected(value: String?, contact: CNContact?, channel: PickedPrivateContact.SelectedChannel?,
                  context captured: PrivateContactPickerContext, state: AppState, recipient: (String?) -> Void) {
        guard context == captured, state.privateContacts.isCurrentPrivateContactPicker(captured) else { return }
        recipient(value)
        guard let value, !value.isEmpty, let contact, let channel else { return }
        do {
            let picked = try PickedPrivateContact(contact: contact, selected: channel, includeSourceIdentifier: false)
            guard picked.selection?.value == value else { return }
            save(picked, context: captured, state: state, selection: picked.selection)
        } catch { status = .mappingFailed("Selected details could not be read") }
    }
    func savePermitted(_ picked: PickedPrivateContact, context captured: PrivateContactPickerContext,
                       state: AppState, adopting: SavedContactReference? = nil, selectedRecord: PermittedContactSelection? = nil) {
        guard context == captured, state.privateContacts.isCurrentPrivateContactPicker(captured), picked.sourceRecordID != nil else { return }
        save(picked, context: captured, state: state, adopting: adopting, selectedRecord: selectedRecord)
    }
    private func save(_ picked: PickedPrivateContact, context captured: PrivateContactPickerContext,
                      state: AppState, adopting: SavedContactReference? = nil,
                      selectedRecord: PermittedContactSelection? = nil, selection: SavedContactSelection? = nil) {
        guard operation == nil, let owner = state.currentMemberIdentity else { status = .failed; return }
        savedResult = nil
        status = .saving
        let originatingTab = state.selectedTab
        let attempt = UUID()
        operationID = attempt
        operation = Task {
            defer { if operationID == attempt { operation = nil; operationID = nil } }
            do {
                let result = try await state.privateContacts.savePickedPrivateContact(picked, context: captured, adopting: adopting,
                    selectedRecord: selectedRecord, selection: selection)
                guard !Task.isCancelled, operationID == attempt, context == captured,
                      state.privateContacts.isCurrentPrivateContactPicker(captured), state.currentMemberIdentity == owner,
                      state.selectedTab == originatingTab else { return }
                if let selected = selection ?? picked.selection, selected.isPresent(in: result.saved.contact.details) {
                    let details = result.saved.contact.details
                    let parts = [details.name?.prefix, details.name?.given, details.name?.middle,
                        details.name?.family, details.name?.suffix].compactMap { $0 }
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    let name = [parts.joined(separator: " "), details.name?.nickname, details.organization?.name]
                        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
                    savedResult = .init(value: .init(reference: .init(owner: owner, contactID: result.saved.contact.id),
                            selection: selected, displayName: name),
                        context: captured, originatingTab: originatingTab)
                }
                switch result.photo {
                case .notSaved(let issue): status = .photoFailed(issue)
                case .unconfirmed: status = .photoUnconfirmed
                case .notSupplied, .saved: status = .saved
                }
            } catch {
                guard !Task.isCancelled, operationID == attempt, context == captured,
                      state.privateContacts.isCurrentPrivateContactPicker(captured), state.currentMemberIdentity == owner,
                      state.selectedTab == originatingTab else { return }
                status = .failed
            }
        }
    }
    func waitForSave() async { await operation?.value }
}

// OS access is separate from device-book import.
struct PermittedContactSelection: Sendable {
    let identifier: String // transient, exact permitted Store record; not transport or identity.
    let picked: PickedPrivateContact?
    let phones: [SavedContactChannel]
    let emails: [SavedContactChannel]
}

func selectedContactReadAllowed(_ status: CNAuthorizationStatus) -> Bool {
    status == .limited || status == .authorized
}

func deviceContactSyncAllowed(_ status: CNAuthorizationStatus, sourceID: String?, book: MemberContacts, explicitConnect: Bool) -> Bool {
    selectedContactReadAllowed(status) && (explicitConnect || sourceID.map { id in book.sources.contains { $0.id == id } } == true)
}

actor SelectedContactReader {
    static var allowed: Bool {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        return selectedContactReadAllowed(status)
    }
    func selected(_ identifier: String) throws -> PermittedContactSelection {
        try Task.checkCancellation()
        guard Self.allowed, !identifier.isEmpty, identifier.utf8.count <= 4096 else { throw CancellationError() }
        let keys = [CNContactIdentifierKey, CNContactNamePrefixKey, CNContactGivenNameKey, CNContactMiddleNameKey,
            CNContactFamilyNameKey, CNContactNameSuffixKey, CNContactNicknameKey, CNContactPreviousFamilyNameKey,
            CNContactPhoneticGivenNameKey, CNContactPhoneticMiddleNameKey, CNContactPhoneticFamilyNameKey,
            CNContactOrganizationNameKey, CNContactJobTitleKey, CNContactDepartmentNameKey, CNContactPhoneticOrganizationNameKey,
            CNContactPhoneNumbersKey, CNContactEmailAddressesKey, CNContactPostalAddressesKey, CNContactUrlAddressesKey,
            CNContactBirthdayKey, CNContactNonGregorianBirthdayKey, CNContactDatesKey, CNContactSocialProfilesKey,
            CNContactInstantMessageAddressesKey, CNContactRelationsKey, CNContactImageDataAvailableKey, CNContactImageDataKey]
        let request = CNContactFetchRequest(keysToFetch: keys.map { $0 as CNKeyDescriptor })
        request.predicate = CNContact.predicateForContacts(withIdentifiers: [identifier])
        var result: PermittedContactSelection?
        var multiple = false
        var oversize = false
        try CNContactStore().enumerateContacts(with: request) { contact, stop in
            if Task.isCancelled { stop.pointee = true; return }
            if result != nil { multiple = true; stop.pointee = true; return }
            if (contact.isKeyAvailable(CNContactPhoneNumbersKey) && contact.phoneNumbers.count > 64) ||
                (contact.isKeyAvailable(CNContactEmailAddressesKey) && contact.emailAddresses.count > 64) {
                oversize = true; stop.pointee = true; return
            }
            let phones = contact.isKeyAvailable(CNContactPhoneNumbersKey) ? contact.phoneNumbers.map {
                SavedContactChannel(label: $0.label ?? "", value: $0.value.stringValue)
            } : []
            let emails = contact.isKeyAvailable(CNContactEmailAddressesKey) ? contact.emailAddresses.map {
                SavedContactChannel(label: $0.label ?? "", value: $0.value as String)
            } : []
            // Endpoint choice remains independent of unsupported rich fields.
            let picked = try? PickedPrivateContact(contact: contact)
            result = .init(identifier: contact.isKeyAvailable(CNContactIdentifierKey) ? contact.identifier : identifier,
                picked: picked?.sourceRecordID != nil ? picked : nil, phones: phones, emails: emails)
        }
        try Task.checkCancellation()
        guard Self.allowed, !multiple, !oversize, let result, result.phones.count <= 64, result.emails.count <= 64,
              (result.phones + result.emails).allSatisfy({ $0.value.utf8.count <= 4096 && $0.label.utf8.count <= 512 }) else {
            throw PickedPrivateContactError.oversize
        }
        return result
    }
    func verify(_ selection: PermittedContactSelection) throws {
        let current = try selected(selection.identifier)
        guard current.identifier == selection.identifier, let picked = selection.picked, let currentPicked = current.picked,
              currentPicked.sourceRecordID == picked.sourceRecordID,
              currentPicked.details == picked.details, currentPicked.photo == picked.photo else { throw CancellationError() }
    }

}


struct PickedPrivateContact: Sendable {
    enum SelectedChannel: Equatable {
        case phone(SavedContactChannel), email(SavedContactChannel)
        var labeledValue: SavedContactChannel {
            switch self {
            case .phone(let value), .email(let value): value
            }
        }
        init?(_ property: CNContactProperty) {
            if property.key == CNContactPhoneNumbersKey, let value = property.value as? CNPhoneNumber {
                self = .phone(.init(label: property.label ?? "", value: value.stringValue))
            } else if property.key == CNContactEmailAddressesKey, let value = property.value as? String {
                self = .email(.init(label: property.label ?? "", value: value))
            } else { return nil }
        }
    }
    let details: SavedContactDetails
    let photo: PickedContactPhoto
    let sourceRecordID: String?
    let selection: SavedContactSelection?

    init(selectedProperty: CNContactProperty) throws {
        try self.init(contact: selectedProperty.contact, selected: SelectedChannel(selectedProperty))
    }

    init(contact: CNContact, selected: SelectedChannel? = nil, includeSourceIdentifier: Bool = true) throws {
        switch selected {
        case .phone(let value): selection = .init(kind: .phone, value: value.value)
        case .email(let value): selection = .init(kind: .email, value: value.value)
        case nil: selection = nil
        }
        let identifierAvailable = includeSourceIdentifier && contact.isKeyAvailable(CNContactIdentifierKey)
        let suppliedIdentifier = identifierAvailable ? contact.identifier : nil
        if let identifier = suppliedIdentifier, !identifier.isEmpty {
            guard identifier.utf8.count <= 4096 else { throw PickedPrivateContactError.oversize }
            sourceRecordID = SHA256.hash(data: Data(identifier.utf8)).map { String(format: "%02x", $0) }.joined()
        } else { sourceRecordID = nil }
        func text(_ key: String, _ value: () -> String) -> String? { contact.isKeyAvailable(key) ? value() : nil }
        var fields = SavedContactDetails()
        let name = SavedContactName(prefix: text(CNContactNamePrefixKey, { contact.namePrefix }),
            given: text(CNContactGivenNameKey, { contact.givenName }), middle: text(CNContactMiddleNameKey, { contact.middleName }),
            family: text(CNContactFamilyNameKey, { contact.familyName }), suffix: text(CNContactNameSuffixKey, { contact.nameSuffix }),
            nickname: text(CNContactNicknameKey, { contact.nickname }),
            phoneticGiven: text(CNContactPhoneticGivenNameKey, { contact.phoneticGivenName }),
            phoneticMiddle: text(CNContactPhoneticMiddleNameKey, { contact.phoneticMiddleName }),
            phoneticFamily: text(CNContactPhoneticFamilyNameKey, { contact.phoneticFamilyName }),
            previousFamily: text(CNContactPreviousFamilyNameKey, { contact.previousFamilyName }))
        if [name.prefix, name.given, name.middle, name.family, name.suffix, name.nickname, name.phoneticGiven,
            name.phoneticMiddle, name.phoneticFamily, name.previousFamily].contains(where: { $0 != nil }) { fields.name = name }
        let organization = SavedContactOrganization(name: text(CNContactOrganizationNameKey, { contact.organizationName }),
            title: text(CNContactJobTitleKey, { contact.jobTitle }), department: text(CNContactDepartmentNameKey, { contact.departmentName }),
            phoneticName: text(CNContactPhoneticOrganizationNameKey, { contact.phoneticOrganizationName }))
        if [organization.name, organization.title, organization.department, organization.phoneticName].contains(where: { $0 != nil }) { fields.organization = organization }
        if contact.isKeyAvailable(CNContactPhoneNumbersKey) {
            guard contact.phoneNumbers.count <= 64 else { throw PickedPrivateContactError.oversize }
            fields.phones = contact.phoneNumbers.map { .init(label: $0.label ?? "", value: $0.value.stringValue) }
        }
        if contact.isKeyAvailable(CNContactEmailAddressesKey) {
            guard contact.emailAddresses.count <= 64 else { throw PickedPrivateContactError.oversize }
            fields.emails = contact.emailAddresses.map { .init(label: $0.label ?? "", value: $0.value as String) }
        }
        if contact.isKeyAvailable(CNContactUrlAddressesKey) {
            guard contact.urlAddresses.count <= 64 else { throw PickedPrivateContactError.oversize }
            fields.urls = contact.urlAddresses.map { .init(label: $0.label ?? "", value: $0.value as String) }
        }
        if contact.isKeyAvailable(CNContactPostalAddressesKey) {
            guard contact.postalAddresses.count <= 64 else { throw PickedPrivateContactError.oversize }
            fields.postalAddresses = contact.postalAddresses.map {
                .init(label: $0.label ?? "", street: $0.value.street, city: $0.value.city, region: $0.value.state,
                    postalCode: $0.value.postalCode, country: $0.value.country, countryCode: $0.value.isoCountryCode,
                    sublocality: $0.value.subLocality, subregion: $0.value.subAdministrativeArea)
            }
        }
        if contact.isKeyAvailable(CNContactBirthdayKey), let birthday = contact.birthday { fields.birthday = try .init(birthday) }
        if contact.isKeyAvailable(CNContactNonGregorianBirthdayKey), let birthday = contact.nonGregorianBirthday { fields.alternateBirthday = try .init(birthday) }
        if contact.isKeyAvailable(CNContactDatesKey) {
            guard contact.dates.count <= 64 else { throw PickedPrivateContactError.oversize }
            fields.dates = try contact.dates.map { .init(label: $0.label ?? "", value: try .init($0.value as DateComponents)) }
        }
        if contact.isKeyAvailable(CNContactSocialProfilesKey) {
            guard contact.socialProfiles.count <= 64 else { throw PickedPrivateContactError.oversize }
            fields.socialAddresses = contact.socialProfiles.map {
                .init(label: $0.label ?? "", service: $0.value.service, username: $0.value.username,
                    userIdentifier: $0.value.userIdentifier, url: $0.value.urlString)
            }
        }
        if contact.isKeyAvailable(CNContactInstantMessageAddressesKey) {
            guard contact.instantMessageAddresses.count <= 64 else { throw PickedPrivateContactError.oversize }
            fields.instantAddresses = contact.instantMessageAddresses.map { .init(label: $0.label ?? "", service: $0.value.service, username: $0.value.username) }
        }
        if contact.isKeyAvailable(CNContactRelationsKey) {
            guard contact.contactRelations.count <= 64 else { throw PickedPrivateContactError.oversize }
            fields.relations = contact.contactRelations.map { .init(label: $0.label ?? "", name: $0.value.name) }
        }
        // The final property itself is supplied even when its contact's list key
        // is unavailable. Preserve that one exact labeled value independently.
        if case .phone(let channel)? = selected {
            if !(fields.phones ?? []).contains(channel) { fields.phones = (fields.phones ?? []) + [channel] }
        }
        if case .email(let channel)? = selected {
            if !(fields.emails ?? []).contains(channel) { fields.emails = (fields.emails ?? []) + [channel] }
        }
        if contact.isKeyAvailable(CNContactImageDataKey), let data = contact.imageData { photo = .supplied(data) }
        else if contact.isKeyAvailable(CNContactThumbnailImageDataKey), let data = contact.thumbnailImageData { photo = .supplied(data) }
        else if contact.isKeyAvailable(CNContactImageDataAvailableKey) {
            photo = contact.imageDataAvailable ? .unusable(.missingProvidedBytes) : .none
        } else { photo = .unavailable }
        try fields.validate()
        details = fields
    }
}

private struct ContactDirectoryKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

private func contactKeys(_ decoder: Decoder, required: Set<String>, optional: Set<String> = []) throws {
    let keys = Set(try decoder.container(keyedBy: ContactDirectoryKey.self).allKeys.map(\.stringValue))
    guard required.isSubset(of: keys), keys.isSubset(of: required.union(optional)) else {
        throw BasstokTransportError.invalidResponse
    }
}


struct SavedContactReference: Codable, Hashable, Sendable {
    let owner: MemberIdentity
    let contactID: String
    private enum CodingKeys: String, CodingKey { case owner, contactID = "contact_id" }
    var isValid: Bool {
        ActivityPush.validReference(owner.accountID) && ActivityPush.validReference(owner.memberID) && owner.memberID != "index" &&
        contactID.utf8.count == 32 && contactID.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

// Cosmetic owner-private photo selection; never sender identity.
struct SavedContactEmailPhoto: Decodable, Equatable, Sendable {
    let address: String
    let contactID: String
    let assetID: String
    enum CodingKeys: String, CodingKey { case address, contactID = "contact_id", assetID = "asset_id" }
    func reference(owner: MemberIdentity) -> SavedContactReference { .init(owner: owner, contactID: contactID) }
    var photo: SavedContactPhoto { .asset(.init(id: assetID)) }
}

struct SavedContactEmailPhotos: Decodable, Sendable {
    let owner: MemberIdentity
    let revision: UInt64
    let items: [SavedContactEmailPhoto]
}

enum ContactDirectoryView: String, Codable, Sendable { case contacts, recipients }
// Nonexclusive server read filters.
enum ContactDirectoryList: String, Codable, CaseIterable, Sendable {
    case all, saved, phone, email, messages, fax
    case textMessages = "text_messages"
}

// Private, nonexclusive exact-target organization.
struct PrivateContactList: Codable, Equatable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    private enum CodingKeys: String, CodingKey { case id, name }
    init(id: String, name: String) { self.id = id; self.name = name }
    init(from decoder: Decoder) throws {
        try contactKeys(decoder, required: ["id", "name"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id); name = try values.decode(String.self, forKey: .name)
        guard isValid else { throw BasstokTransportError.invalidResponse }
    }
    static func validID(_ id: String) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 128 && name == name.trimmingCharacters(in: .whitespacesAndNewlines) &&
            !name.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }
    var isValid: Bool { Self.validID(id) && Self.validName(name) }
}
struct PrivateContactListPage: Codable, Sendable {
    let revision: UInt64
    let items: [PrivateContactList]
    let nextCursor: String?
    private enum CodingKeys: String, CodingKey { case revision, items, nextCursor = "next_cursor" }
    init(revision: UInt64, items: [PrivateContactList], nextCursor: String? = nil) {
        self.revision = revision; self.items = items; self.nextCursor = nextCursor
    }
    init(from decoder: Decoder) throws {
        try contactKeys(decoder, required: ["revision", "items"], optional: ["next_cursor"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        revision = try values.decode(UInt64.self, forKey: .revision)
        items = try values.decode([PrivateContactList].self, forKey: .items)
        nextCursor = try values.decodeIfPresent(String.self, forKey: .nextCursor)
        guard items.count <= 100, items.allSatisfy(\.isValid), Set(items.map(\.id)).count == items.count,
              nextCursor.map({ !$0.isEmpty && $0.utf8.count <= 4096 }) ?? true else { throw BasstokTransportError.invalidResponse }
    }
}
struct PrivateContactListResult: Codable, Sendable {
    let revision: UInt64
    let list: PrivateContactList
    private enum CodingKeys: String, CodingKey { case revision, list }
    init(revision: UInt64, list: PrivateContactList) { self.revision = revision; self.list = list }
    init(from decoder: Decoder) throws {
        try contactKeys(decoder, required: ["revision", "list"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        revision = try values.decode(UInt64.self, forKey: .revision); list = try values.decode(PrivateContactList.self, forKey: .list)
    }
}

@MainActor @Observable
final class PrivateContactListsPresentation {
    private var scope: PersonalPresentation.Scope?
    private var generation = UUID()
    private(set) var items: [PrivateContactList] = []
    private(set) var revision: UInt64?
    private(set) var nextCursor: String?
    private(set) var busy = false
    private(set) var loaded = false
    private(set) var failed = false
    private(set) var discardedEarlier = false
    func clear() {
        generation = UUID(); scope = nil; items = []; revision = nil; nextCursor = nil
        busy = false; loaded = false; failed = false; discardedEarlier = false
    }
    private func current(_ state: AppState, _ attempt: UUID) -> Bool {
        generation == attempt && scope == state.personalPresentationScope && state.privateContacts.canRead && state.selectedTab == .contacts
    }
    func load(state: AppState, more: Bool = false) async {
        guard !Task.isCancelled, state.privateContacts.canRead, state.selectedTab == .contacts else { return }
        if scope != state.personalPresentationScope { clear(); scope = state.personalPresentationScope }
        guard !busy, !more || nextCursor != nil else { return }
        let attempt = UUID(); generation = attempt; busy = true; failed = false
        defer { if generation == attempt { busy = false } }
        do {
            let page = try await state.privateContacts.privateContactLists(cursor: more ? nextCursor : nil)
            guard !Task.isCancelled, current(state, attempt) else { return }
            guard !more || revision == page.revision else { throw BasstokTransportError.invalidResponse }
            var result = more ? items : []
            for item in page.items {
                guard !result.contains(where: { $0.id == item.id }) else { throw BasstokTransportError.invalidResponse }
                result.append(item)
            }
            if !more { discardedEarlier = false }
            if result.count > 200 { result.removeFirst(result.count - 200); discardedEarlier = true }
            items = result; revision = page.revision; nextCursor = page.nextCursor; loaded = true
        } catch {
            guard !Task.isCancelled, current(state, attempt) else { return }
            if let denial = error as? BasstokAPIError, [401, 403, 404, 421].contains(denial.status) { clear(); return }
            if (error as? BasstokAPIError)?.status == 409 { nextCursor = nil }
            failed = true
        }
    }
    func save(name: String, id: String? = nil, state: AppState) async -> PrivateContactList? {
        guard !busy, let revision, current(state, generation) else { return nil }
        let attempt = generation; busy = true; failed = false
        defer { if generation == attempt { busy = false } }
        do {
            let result = try await state.privateContacts.savePrivateContactList(name: name, revision: revision, id: id)
            guard current(state, attempt) else { return nil }
            self.revision = result.revision; nextCursor = nil
            if let index = items.firstIndex(where: { $0.id == result.list.id }) { items[index] = result.list }
            else { items.append(result.list) }
            if items.count > 200 { items.removeFirst(); discardedEarlier = true }
            return result.list
        } catch { if current(state, attempt) { failed = true }; return nil }
    }
    func remove(_ list: PrivateContactList, state: AppState) async -> Bool {
        guard !busy, let revision, items.contains(list), current(state, generation) else { return false }
        let attempt = generation; busy = true; failed = false
        defer { if generation == attempt { busy = false } }
        do {
            try await state.privateContacts.deletePrivateContactList(id: list.id, revision: revision)
            guard current(state, attempt) else { return false }
            self.revision = revision + 1; items.removeAll { $0.id == list.id }; nextCursor = nil
            return true
        } catch { if current(state, attempt) { failed = true }; return false }
    }
}

enum ContactDirectorySort: String, Codable, CaseIterable, Sendable { case recent, name
    var title: String { self == .recent ? "Recent" : "Name" }
}

// Exact source locators are hints until
// the owner-scoped activity read reauthorizes the original communication.
enum ContactDeletionPhase: String, Codable, Hashable, Sendable { case moved, permanent }
enum ContactEmailDeletionProvenance: String, Codable, Hashable, Sendable { case claimed, outgoing }
enum ContactActivitySource: Codable, Hashable, Sendable {
    case call(owner: MemberIdentity, id: String, before: UInt64)
    case text(owner: MemberIdentity, id: String)
    case fax(owner: MemberIdentity, id: String)
    case email(EmailLocator)
    case emailDraft(EmailLocator, revision: UInt64)
    case message(chat: ChatLocator, id: String, sequence: UInt64)
    case phoneSelection(SavedContactReference, requestID: String)
    case chatDeletion(owner: MemberIdentity, chat: ChatLocator, requestID: String, phase: ContactDeletionPhase, revision: UInt64)
    case emailDeletion(EmailLocator, phase: ContactDeletionPhase, occurredAtMS: Int64, counterpart: ContactEmailDeletionProvenance)
    private enum Keys: String, CodingKey {
        case type, owner, callID = "call_id", before = "before_sequence", recordID = "record_id"
        case email, chat, messageID = "message_id", sequence, revision, contactID = "contact_id", requestID = "request_id"
        case phase, occurredAtMS = "occurred_at_ms", counterpart
    }
    var isValid: Bool {
        func identity(_ owner: MemberIdentity) -> Bool {
            ActivityPush.validReference(owner.accountID) && ActivityPush.validReference(owner.memberID)
        }
        switch self {
        case .chatDeletion(let owner, let chat, let requestID, _, let revision):
            return identity(owner) && ActivityPush.validReference(chat.ownerAccountID) && ActivityPush.validReference(chat.chatID) &&
                UUID(uuidString: requestID)?.uuidString.lowercased() == requestID && revision > 0 && revision < UInt64.max
        case .emailDeletion(let locator, _, let at, _):
            return ContactActivitySource.email(locator).isValid && locator.sequence < UInt64.max && at > 0 && at <= 253402300799999
        case .phoneSelection(let reference, let requestID): return reference.isValid && SavedContactCapturePurpose(type: .phoneSelection, requestID: requestID).isValid
        case .call(let owner, let id, let before): return identity(owner) && id.utf8.count == 64 && ActivityPush.validReference(id) && before > 0
        case .text(let owner, let id), .fax(let owner, let id): return identity(owner) && UUID(uuidString: id) != nil
        case .email(let locator): return ActivityPush.validReference(locator.mailbox.accountID) &&
            ActivityPush.validReference(locator.mailbox.mailboxID) && ActivityPush.validReference(locator.emailID) && locator.sequence > 0
        case .emailDraft(let locator, let revision): return revision > 0 && revision < UInt64.max && ContactActivitySource.email(locator).isValid
        case .message(let chat, let id, let sequence): return ActivityPush.validReference(chat.ownerAccountID) &&
            ActivityPush.validReference(chat.chatID) && ActivityPush.validReference(id) && sequence > 0
        }
    }
    func belongs(to owner: MemberIdentity) -> Bool {
        switch self {
        case .call(let source, _, _), .text(let source, _), .fax(let source, _), .chatDeletion(let source, _, _, _, _): source == owner
        case .phoneSelection(let reference, _): reference.owner == owner
        case .email(let email), .emailDraft(let email, _), .emailDeletion(let email, _, _, _): email.mailbox.accountID == owner.accountID && email.mailbox.mailboxID == owner.memberID
        case .message: true // Original Chat read owns cross-Account participation/admission.
        }
    }
    init(from decoder: Decoder) throws {
        let v = try decoder.container(keyedBy: Keys.self)
        switch try v.decode(String.self, forKey: .type) {
        case "chat_deletion":
            try contactKeys(decoder, required: ["type", "owner", "chat", "request_id", "phase", "revision"])
            self = .chatDeletion(owner: try v.decode(MemberIdentity.self, forKey: .owner),
                chat: try v.decode(ChatLocator.self, forKey: .chat), requestID: try v.decode(String.self, forKey: .requestID),
                phase: try v.decode(ContactDeletionPhase.self, forKey: .phase), revision: try v.decode(UInt64.self, forKey: .revision))
        case "email_deletion":
            try contactKeys(decoder, required: ["type", "email", "phase", "occurred_at_ms", "counterpart"])
            self = .emailDeletion(try v.decode(EmailLocator.self, forKey: .email),
                phase: try v.decode(ContactDeletionPhase.self, forKey: .phase),
                occurredAtMS: try v.decode(Int64.self, forKey: .occurredAtMS),
                counterpart: try v.decode(ContactEmailDeletionProvenance.self, forKey: .counterpart))
        case "phone_selection":
            try contactKeys(decoder, required: ["type", "owner", "contact_id", "request_id"])
            self = .phoneSelection(.init(owner: try v.decode(MemberIdentity.self, forKey: .owner),
                contactID: try v.decode(String.self, forKey: .contactID)), requestID: try v.decode(String.self, forKey: .requestID))
        case "call":
            try contactKeys(decoder, required: ["type", "owner", "call_id", "before_sequence"])
            self = .call(owner: try v.decode(MemberIdentity.self, forKey: .owner), id: try v.decode(String.self, forKey: .callID), before: try v.decode(UInt64.self, forKey: .before))
        case "text", "fax":
            try contactKeys(decoder, required: ["type", "owner", "record_id"])
            let owner = try v.decode(MemberIdentity.self, forKey: .owner), id = try v.decode(String.self, forKey: .recordID)
            self = try v.decode(String.self, forKey: .type) == "text" ? .text(owner: owner, id: id) : .fax(owner: owner, id: id)
        case "email":
            try contactKeys(decoder, required: ["type", "email"])
            self = .email(try v.decode(EmailLocator.self, forKey: .email))
        case "email_draft":
            try contactKeys(decoder, required: ["type", "email", "revision"])
            self = .emailDraft(try v.decode(EmailLocator.self, forKey: .email), revision: try v.decode(UInt64.self, forKey: .revision))
        case "message":
            try contactKeys(decoder, required: ["type", "chat", "message_id", "sequence"])
            self = .message(chat: try v.decode(ChatLocator.self, forKey: .chat), id: try v.decode(String.self, forKey: .messageID), sequence: try v.decode(UInt64.self, forKey: .sequence))
        default: throw BasstokTransportError.invalidResponse
        }
        guard isValid else { throw BasstokTransportError.invalidResponse }
    }
    func encode(to encoder: Encoder) throws {
        guard isValid else { throw BasstokTransportError.invalidResponse }
        var v = encoder.container(keyedBy: Keys.self)
        switch self {
        case .chatDeletion(let owner, let chat, let requestID, let phase, let revision):
            try v.encode("chat_deletion", forKey: .type); try v.encode(owner, forKey: .owner)
            try v.encode(chat, forKey: .chat); try v.encode(requestID, forKey: .requestID); try v.encode(phase, forKey: .phase); try v.encode(revision, forKey: .revision)
        case .emailDeletion(let email, let phase, let at, let counterpart):
            try v.encode("email_deletion", forKey: .type); try v.encode(email, forKey: .email)
            try v.encode(phase, forKey: .phase); try v.encode(at, forKey: .occurredAtMS); try v.encode(counterpart, forKey: .counterpart)
        case .phoneSelection(let reference, let requestID):
            try v.encode("phone_selection", forKey: .type); try v.encode(reference.owner, forKey: .owner)
            try v.encode(reference.contactID, forKey: .contactID); try v.encode(requestID, forKey: .requestID)
        case .call(let owner, let id, let before):
            try v.encode("call", forKey: .type); try v.encode(owner, forKey: .owner)
            try v.encode(id, forKey: .callID); try v.encode(before, forKey: .before)
        case .text(let owner, let id), .fax(let owner, let id):
            if case .text = self { try v.encode("text", forKey: .type) } else { try v.encode("fax", forKey: .type) }
            try v.encode(owner, forKey: .owner); try v.encode(id, forKey: .recordID)
        case .email(let email): try v.encode("email", forKey: .type); try v.encode(email, forKey: .email)
        case .emailDraft(let email, let revision):
            try v.encode("email_draft", forKey: .type); try v.encode(email, forKey: .email); try v.encode(revision, forKey: .revision)
        case .message(let chat, let id, let sequence):
            try v.encode("message", forKey: .type); try v.encode(chat, forKey: .chat)
            try v.encode(id, forKey: .messageID); try v.encode(sequence, forKey: .sequence)
        }
    }
}

enum ContactDraftDisposition: Codable, Hashable, Sendable {
    case editing, frozen, failed(EmailLocator), unconfirmed(EmailLocator)
    private enum Keys: String, CodingKey { case type, result }
    var result: EmailLocator? { switch self { case .failed(let value), .unconfirmed(let value): value; default: nil } }
    var status: String? { switch self {
        case .editing: nil
        case .frozen: "Send result pending"
        case .failed: "Email was not sent"
        case .unconfirmed: "Sending not confirmed"
    } }
    init(from decoder: Decoder) throws {
        let v = try decoder.container(keyedBy: Keys.self)
        let type = try v.decode(String.self, forKey: .type)
        try contactKeys(decoder, required: type == "failed" || type == "unconfirmed" ? ["type", "result"] : ["type"])
        switch type {
        case "editing": self = .editing
        case "frozen": self = .frozen
        case "failed": self = .failed(try v.decode(EmailLocator.self, forKey: .result))
        case "unconfirmed": self = .unconfirmed(try v.decode(EmailLocator.self, forKey: .result))
        default: throw BasstokTransportError.invalidResponse
        }
    }
    func encode(to encoder: Encoder) throws {
        var v = encoder.container(keyedBy: Keys.self)
        switch self {
        case .editing: try v.encode("editing", forKey: .type)
        case .frozen: try v.encode("frozen", forKey: .type)
        case .failed(let result): try v.encode("failed", forKey: .type); try v.encode(result, forKey: .result)
        case .unconfirmed(let result): try v.encode("unconfirmed", forKey: .type); try v.encode(result, forKey: .result)
        }
    }
}

struct ContactDraftOpen: Sendable { let mailbox: Mailbox; let email: Email }

struct ContactActivity: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case call, sms, fax, email, message, emailDraft = "email_draft", phoneSelection = "phone_selection"
        case chatDeletion = "chat_deletion", emailDeletion = "email_deletion"
        var title: String { switch self {
            case .call: "Call"; case .sms: "SMS"; case .fax: "Fax"; case .email: "Email"; case .message: "Message"; case .emailDraft: "Email draft"; case .phoneSelection: "Selected in Phone"
            case .chatDeletion: "Moved to Deleted"; case .emailDeletion: "Moved to Trash"
        } }
        var symbol: String { switch self {
            case .call: "phone"; case .sms: "phone.bubble"; case .fax: "printer"; case .email: "envelope"; case .message: "message"; case .emailDraft: "doc"; case .phoneSelection: "person.crop.circle"
            case .chatDeletion, .emailDeletion: "trash"
        } }
    }
    let kind: Kind
    let occurredAtMS: Int64?
    let source: ContactActivitySource
    var call: RecentPhoneCall.Summary? = nil
    var draft: ContactDraftDisposition? = nil
    var id: ContactActivitySource { source }
    var canOpen: Bool { ![.phoneSelection, .chatDeletion, .emailDeletion].contains(kind) }
    var date: Date? { occurredAtMS.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
    var text: String { text(relativeTo: Date()) }
    var title: String { switch source {
        case .chatDeletion(_, _, _, .permanent, _), .emailDeletion(_, .permanent, _, _): "Permanently deleted"
        default: kind.title
    } }
    private var connectedSeconds: UInt64? { call?.completion?.connectedSeconds }

    // The original call owns connected duration.
    func text(relativeTo now: Date) -> String {
        if let duration = call?.completion?.durationText {
            let time = date.map { " · " + $0.basstokActivityRelativeText(relativeTo: now, namedUnits: true) } ?? ""
            return localized("Call") + " · " + duration + time
        }
        return title + (date.map { " · " + (kind == .emailDraft ? "Created " : "") + $0.basstokActivityRelativeText(relativeTo: now) } ?? "")
    }

    static func == (a: Self, b: Self) -> Bool {
        a.kind == b.kind && a.occurredAtMS == b.occurredAtMS && a.source == b.source &&
            a.draft == b.draft && a.connectedSeconds == b.connectedSeconds
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(kind)
        hasher.combine(occurredAtMS)
        hasher.combine(source)
        hasher.combine(draft)
        hasher.combine(connectedSeconds)
    }
    var isValid: Bool {
        guard source.isValid, occurredAtMS.map({ $0 > 0 && $0 <= 253402300799999 }) ?? true else { return false }
        if case .emailDraft(let original, _) = source {
            guard kind == .emailDraft, call == nil, occurredAtMS != nil, let draft else { return false }
            if let result = draft.result {
                return result.mailbox == original.mailbox && result.emailID != original.emailID && result.sequence > original.sequence &&
                    ContactActivitySource.email(result).isValid
            }
            return true
        }
        guard draft == nil else { return false }
        switch source {
        case .chatDeletion: return kind == .chatDeletion && call == nil && occurredAtMS != nil
        case .emailDeletion(_, _, let at, _): return kind == .emailDeletion && call == nil && occurredAtMS == at
        case .phoneSelection: return kind == .phoneSelection && call == nil && occurredAtMS != nil
        case .call(let owner, let id, _): return kind == .call && (call.map {
            $0.id == id && $0.owner == .personal(memberID: owner.memberID) && $0.direction == .outgoing &&
                $0.completion != nil && RecentPhoneCall(call: $0, active: false).isValid
        } ?? true)
        case .text: return kind == .sms && call == nil
        case .fax: return kind == .fax && call == nil
        case .email: return kind == .email && call == nil
        case .emailDraft: return false // Validated above.
        case .message: return [.message, .sms, .fax].contains(kind) && call == nil
        }
    }
    private enum CodingKeys: String, CodingKey { case kind, occurredAtMS = "occurred_at_ms", source, call, draft }
    init(kind: Kind, occurredAtMS: Int64?, source: ContactActivitySource, draft: ContactDraftDisposition? = nil) {
        self.kind = kind; self.occurredAtMS = occurredAtMS; self.source = source; self.draft = draft
    }
    init(from decoder: Decoder) throws {
        try contactKeys(decoder, required: ["kind", "source"], optional: ["occurred_at_ms", "call", "draft"])
        let v = try decoder.container(keyedBy: CodingKeys.self)
        kind = try v.decode(Kind.self, forKey: .kind); occurredAtMS = try v.decodeIfPresent(Int64.self, forKey: .occurredAtMS)
        source = try v.decode(ContactActivitySource.self, forKey: .source); call = try v.decodeIfPresent(RecentPhoneCall.Summary.self, forKey: .call)
        draft = try v.decodeIfPresent(ContactDraftDisposition.self, forKey: .draft)
        guard isValid else { throw BasstokTransportError.invalidResponse }
    }
    func encode(to encoder: Encoder) throws {
        var v = encoder.container(keyedBy: CodingKeys.self)
        try v.encode(kind, forKey: .kind); try v.encodeIfPresent(occurredAtMS, forKey: .occurredAtMS); try v.encode(source, forKey: .source)
        try v.encodeIfPresent(draft, forKey: .draft)
        // The returned call summary is current read presentation, never input authority.
    }
}

struct ContactActivityPage: Decodable, Sendable {
    let items: [ContactActivity]
    let nextCursor: String?
    enum CodingKeys: String, CodingKey { case items, nextCursor = "next_cursor" }
    init(from decoder: Decoder) throws {
        try contactKeys(decoder, required: ["items"], optional: ["next_cursor"])
        let v = try decoder.container(keyedBy: CodingKeys.self)
        items = try v.decode([ContactActivity].self, forKey: .items); nextCursor = try v.decodeIfPresent(String.self, forKey: .nextCursor)
        guard items.count <= 100, Set(items.map(\.id)).count == items.count,
              nextCursor.map({ !$0.isEmpty && $0.utf8.count <= 4096 }) ?? true else { throw BasstokTransportError.invalidResponse }
    }
}


enum ContactTarget: Codable, Hashable, Sendable {
    case phone(String), email(String), member(MemberIdentity), savedContact(SavedContactReference)

    var recipient: String? {
        switch self {
        case .phone(let number): number
        case .email(let address): address
        case .member, .savedContact: nil
        }
    }

    var key: String {
        switch self {
        case .phone(let number): "phone:" + number
        case .email(let address): "email:" + address
        case .member(let member): "member:" + member.accountID + ":" + member.memberID
        case .savedContact(let saved): "saved_contact:" + saved.owner.accountID + ":" + saved.owner.memberID + ":" + saved.contactID
        }
    }
    var value: String? {
        switch self {
        case .phone(let number): PhoneCall.displayNumber(number)
        case .email(let address): address
        case .member, .savedContact: nil
        }
    }
    func avatarMember(currentMember: MemberIdentity, verifiedNumber: String?) -> MemberIdentity? {
        switch self {
        case .member(let member) where member.accountID == currentMember.accountID:
            member
        case .phone(let number) where number == verifiedNumber && PhoneCall.validNumber(number):
            currentMember
        default:
            nil
        }
    }
    var isValid: Bool {
        switch self {
        case .phone(let number):
            let digits = number.hasPrefix("+") ? number.dropFirst() : number[...]
            return number.utf8.count <= 32 && !digits.isEmpty && digits.utf8.allSatisfy { (48...57).contains($0) }
        case .email(let address):
            return newMessageEmailAddress(address) == address && address.split(separator: "@").last.map { $0 == $0.lowercased() } == true
        case .member(let member):
            return ActivityPush.validReference(member.accountID) && ActivityPush.validReference(member.memberID)
        case .savedContact(let saved): return saved.isValid
        }
    }
    private enum CodingKeys: String, CodingKey { case type, number, address, member, owner, contactID = "contact_id" }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .type) {
        case "phone":
            try contactKeys(decoder, required: ["type", "number"])
            self = .phone(try values.decode(String.self, forKey: .number))
        case "email":
            try contactKeys(decoder, required: ["type", "address"])
            self = .email(try values.decode(String.self, forKey: .address))
        case "member":
            try contactKeys(decoder, required: ["type", "member"])
            try contactKeys(values.superDecoder(forKey: .member), required: ["account_id", "member_id"])
            self = .member(try values.decode(MemberIdentity.self, forKey: .member))
        case "saved_contact":
            try contactKeys(decoder, required: ["type", "owner", "contact_id"])
            try contactKeys(values.superDecoder(forKey: .owner), required: ["account_id", "member_id"])
            self = .savedContact(.init(owner: try values.decode(MemberIdentity.self, forKey: .owner),
                contactID: try values.decode(String.self, forKey: .contactID)))
        default: throw BasstokTransportError.invalidResponse
        }
        guard isValid else { throw BasstokTransportError.invalidResponse }
    }
    func encode(to encoder: Encoder) throws {
        guard isValid else { throw BasstokTransportError.invalidResponse }
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .phone(let number):
            try values.encode("phone", forKey: .type); try values.encode(number, forKey: .number)
        case .email(let address):
            try values.encode("email", forKey: .type); try values.encode(address, forKey: .address)
        case .member(let member):
            try values.encode("member", forKey: .type); try values.encode(member, forKey: .member)
        case .savedContact(let saved):
            try values.encode("saved_contact", forKey: .type); try values.encode(saved.owner, forKey: .owner)
            try values.encode(saved.contactID, forKey: .contactID)
        }
    }
}

enum ContactReason: String, Codable, CaseIterable, Sendable {
    case addressBook = "address_book", called, emailed, texted, faxed, messaged, connected
    var title: String {
        switch self {
        case .addressBook: "Saved contact"
        case .called: "Called"
        case .emailed: "Emailed"
        case .texted: "SMS"
        case .faxed: "Faxed"
        case .messaged: "Messaged"
        case .connected: "Connected"
        }
    }
}

enum ContactAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case call, email, sms, fax, basstokMessage = "basstok_message"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .call: "Call"
        case .email: "Send Email"
        case .sms: "Send Text Message"
        case .fax: "Send Fax"
        case .basstokMessage: "Basstok Message"
        }
    }
    var symbol: String {
        switch self {
        case .call: "phone"
        case .email: "envelope"
        case .sms: "phone.bubble"
        case .fax: "printer"
        case .basstokMessage: "message"
        }
    }
}

// Hints arrange review actions; they never
// establish carrier capability, identity, funding or permission to communicate.
struct SavedContactPhonePresentation {
    let primaryActions: [ContactAction]
    let otherActions: [ContactAction]
    let number: PhoneNumberPresentation

    init(_ phone: SavedContactChannel) {
        let label = CNLabeledValue<NSString>.localizedString(forLabel: phone.label)
        if [CNLabelPhoneNumberHomeFax, CNLabelPhoneNumberWorkFax, CNLabelPhoneNumberOtherFax].contains(phone.label) ||
           label.localizedCaseInsensitiveContains("fax") {
            primaryActions = [.fax]; otherActions = [.call, .sms]
        } else {
            primaryActions = [.call, .sms]; otherActions = [.fax]
        }
        // No default region: a local number cannot acquire a guessed country.
        number = PhoneNumberPresentation(e164: PhoneDialNumber(phone.value).e164)
    }
}

// One transient, explicitly requested export.
// Re-read the exact record; the vCard helper never receives owner/source IDs.
@MainActor @Observable
final class SavedContactSharePresentation {
    struct Request: Identifiable {
        let id = UUID()
        let reference: SavedContactReference
        let scope: PersonalPresentation.Scope
        let authorization: AppState.PresentationPublicationFence
        let displayName: String
        let payload: SavedContactSharing.Payload
    }
    enum Failure: Equatable { case unavailable, tooLarge, unsupported([SavedContactSharing.Field]) }
    private(set) var request: Request?
    private(set) var failure: Failure?
    private(set) var busy = false
    private var generation = UUID()

    func clear() { generation = UUID(); request = nil; failure = nil; busy = false }

    func isCurrent(_ request: Request, state: AppState) -> Bool {
        self.request?.id == request.id && state.privateContacts.canRead &&
            request.reference.owner == state.currentMemberIdentity &&
            request.scope == state.personalPresentationScope && state.canPublishPresentation(request.authorization)
    }

    func prepare(_ reference: SavedContactReference, displayName: String, state: AppState) async {
        clear()
        guard reference.isValid, state.privateContacts.canRead, reference.owner == state.currentMemberIdentity else {
            failure = .unavailable; return
        }
        let selected = generation
        let scope = state.personalPresentationScope
        let authorization = state.presentationPublicationFence()
        func current() -> Bool {
            selected == generation && !Task.isCancelled && state.privateContacts.canRead &&
                reference.owner == state.currentMemberIdentity && scope == state.personalPresentationScope &&
                state.canPublishPresentation(authorization)
        }
        busy = true
        defer { if selected == generation { busy = false } }
        do {
            let record = try await state.privateContacts.savedPrivateContact(reference)
            guard current() else { return }
            let payload = try SavedContactSharing.payload(details: record.contact.details, displayLabel: displayName)
            guard current() else { return }
            request = .init(reference: reference, scope: scope, authorization: authorization,
                displayName: displayName, payload: payload)
        } catch {
            guard current() else { return }
            switch error {
            case SavedContactSharing.SharingError.oversizedPayload: failure = .tooLarge
            case SavedContactSharing.SharingError.unsupportedFields(let fields): failure = .unsupported(fields)
            default: failure = .unavailable
            }
        }
    }
}

// One supplied name contribution,
// including its exact origin. Neither text nor an endpoint resolves a record.
enum ContactDisplayNameSource: Codable, Hashable, Sendable {
    enum PlainKind: String, Codable, Hashable, Sendable { case endpoint, source, device, `override` }
    case plain(PlainKind)
    case savedContact(SavedContactReference)
    case ambiguous
    private enum Keys: String, CodingKey { case type, kind, owner, contactID = "contact_id" }
    var priority: Int {
        switch self {
        case .plain(.endpoint): 0
        case .plain(.source): 1
        case .savedContact, .ambiguous: 2
        case .plain(.device): 3
        case .plain(.override): 4
        }
    }
    var savedReference: SavedContactReference? { if case .savedContact(let reference) = self { reference } else { nil } }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        switch try values.decode(String.self, forKey: .type) {
        case "plain":
            try contactKeys(decoder, required: ["type", "kind"])
            self = .plain(try values.decode(PlainKind.self, forKey: .kind))
        case "saved_contact":
            try contactKeys(decoder, required: ["type", "owner", "contact_id"])
            let reference = SavedContactReference(owner: try values.decode(MemberIdentity.self, forKey: .owner),
                contactID: try values.decode(String.self, forKey: .contactID))
            guard reference.isValid else { throw BasstokTransportError.invalidResponse }
            self = .savedContact(reference)
        case "ambiguous": try contactKeys(decoder, required: ["type"]); self = .ambiguous
        default: throw BasstokTransportError.invalidResponse
        }
    }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: Keys.self)
        switch self {
        case .plain(let kind): try values.encode("plain", forKey: .type); try values.encode(kind, forKey: .kind)
        case .savedContact(let reference):
            guard reference.isValid else { throw BasstokTransportError.invalidResponse }
            try values.encode("saved_contact", forKey: .type); try values.encode(reference.owner, forKey: .owner)
            try values.encode(reference.contactID, forKey: .contactID)
        case .ambiguous: try values.encode("ambiguous", forKey: .type)
        }
    }
}

struct ContactDisplayName: Codable, Hashable, Sendable {
    let text: String
    let source: ContactDisplayNameSource
    private enum CodingKeys: String, CodingKey { case text, source }
    init(text: String, source: ContactDisplayNameSource = .plain(.source)) { self.text = text; self.source = source }
    var isValid: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= 512 &&
            !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) &&
            (source.savedReference?.isValid ?? true)
    }
    init(from decoder: Decoder) throws {
        try contactKeys(decoder, required: ["text", "source"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        text = try values.decode(String.self, forKey: .text)
        source = try values.decode(ContactDisplayNameSource.self, forKey: .source)
        guard isValid else { throw BasstokTransportError.invalidResponse }
    }
    func merging(_ supplied: Self) -> Self {
        if supplied.source.priority > source.priority { return supplied }
        if source.priority == 2 && supplied.source.priority == 2 && source != supplied.source {
            return .init(text: text, source: .ambiguous)
        }
        return self
    }
}

struct ContactDirectoryEntry: Codable, Hashable, Identifiable, Sendable {
    let target: ContactTarget
    let name: ContactDisplayName
    var displayName: String { name.text }
    let reasons: [ContactReason]
    let actions: [ContactAction]
    let chat: ChatLocator?
    let latest: ContactActivity?
    var id: ContactTarget { target }
    var avatarTarget: ContactTarget { name.source.savedReference.map(ContactTarget.savedContact) ?? target }
    var title: String {
        if case let .phone(number) = target,
           displayName == number || (displayName.hasPrefix("+") && PhoneDialNumber(displayName, defaultRegion: nil).e164 == number) {
            return target.value ?? displayName
        }
        return displayName
    }
    var secondaryValue: String? {
        guard let value = target.value, value != title else { return nil }
        return value
    }
    var reasonText: String { latest?.text ?? "" }
    var alphabeticalSection: String {
        let first = String(displayName.prefix(1)).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current).uppercased()
        return first.count == 1 && first >= "A" && first <= "Z" ? first : "#"
    }
    init(target: ContactTarget, displayName: String, reasons: [ContactReason], actions: [ContactAction], chat: ChatLocator? = nil, latest: ContactActivity? = nil) {
        self.init(target: target, name: .init(text: displayName), reasons: reasons, actions: actions, chat: chat, latest: latest)
    }
    init(target: ContactTarget, name: ContactDisplayName, reasons: [ContactReason], actions: [ContactAction], chat: ChatLocator? = nil, latest: ContactActivity? = nil) {
        self.target = target; self.name = name; self.reasons = reasons; self.actions = actions; self.chat = chat; self.latest = latest
    }
    var isValid: Bool {
        guard latest?.isValid ?? true, latest.map({ ![ContactActivity.Kind.emailDraft, .chatDeletion, .emailDeletion].contains($0.kind) }) ?? true, target.isValid, name.isValid,
              Set(reasons).count == reasons.count, Set(actions).count == actions.count else { return false }
        if let reference = name.source.savedReference {
            guard reasons.contains(.addressBook) else { return false }
            switch target {
            case .phone, .email: break
            case .savedContact(let target): if reference != target { return false }
            case .member: return false
            }
        }
        if let latest, case .phoneSelection(let reference, _) = latest.source, target != .savedContact(reference) { return false }
        switch target {
        case .savedContact: return chat == nil && actions.isEmpty
        case .phone: return chat == nil && actions.allSatisfy { [.call, .sms, .fax].contains($0) }
        case .email: return chat == nil && actions.allSatisfy { $0 == .email }
        case .member:
            return actions.allSatisfy { $0 == .basstokMessage } && (!actions.contains(.basstokMessage) || chat != nil) &&
                (chat.map { ActivityPush.validReference($0.ownerAccountID) && ActivityPush.validReference($0.chatID) } ?? true)
        }
    }
    private enum CodingKeys: String, CodingKey { case target, name = "display_name", reasons, actions, chat, latest }
    init(from decoder: Decoder) throws {
        try contactKeys(decoder, required: ["target", "display_name", "reasons", "actions"], optional: ["chat", "latest"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        target = try values.decode(ContactTarget.self, forKey: .target)
        name = try values.decode(ContactDisplayName.self, forKey: .name)
        reasons = try values.decode([ContactReason].self, forKey: .reasons)
        actions = try values.decode([ContactAction].self, forKey: .actions)
        if values.contains(.chat) {
            try contactKeys(values.superDecoder(forKey: .chat), required: ["owner_account_id", "chat_id"])
            chat = try values.decode(ChatLocator.self, forKey: .chat)
        } else { chat = nil }
        latest = try values.decodeIfPresent(ContactActivity.self, forKey: .latest)
        guard isValid else { throw BasstokTransportError.invalidResponse }
    }
    func merging(_ newer: Self) throws -> Self {
        guard target == newer.target else {
            throw BasstokTransportError.invalidResponse
        }
        return .init(target: target, name: name.merging(newer.name),
            reasons: ContactReason.allCases.filter { reasons.contains($0) || newer.reasons.contains($0) },
            actions: ContactAction.allCases.filter { actions.contains($0) || newer.actions.contains($0) }, chat: newer.chat ?? chat, latest: newer.latest ?? latest)
    }
}

struct ContactDirectoryPage: Codable, Sendable {
    let items: [ContactDirectoryEntry]
    let nextCursor: String?
    enum CodingKeys: String, CodingKey { case items, nextCursor = "next_cursor" }
    init(items: [ContactDirectoryEntry], nextCursor: String? = nil) { self.items = items; self.nextCursor = nextCursor }
    init(from decoder: Decoder) throws {
        try contactKeys(decoder, required: ["items"], optional: ["next_cursor"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        items = try values.decode([ContactDirectoryEntry].self, forKey: .items)
        nextCursor = try values.decodeIfPresent(String.self, forKey: .nextCursor)
        guard items.count <= 100, nextCursor.map({ !$0.isEmpty && $0.utf8.count <= 4096 }) ?? true else {
            throw BasstokTransportError.invalidResponse
        }
    }
}

struct ContactNameSelection: Codable, Equatable, Sendable {
    var view: ContactDirectoryView = .contacts
    var sort: ContactDirectorySort = .recent
    var list: ContactDirectoryList = .all
    var customList: String?
    var query = ""
    var cursor: String?
    var hidden = false
    var limit = 50
    private enum CodingKeys: String, CodingKey { case view, sort, list, query, cursor, hidden, limit, customList = "custom_list" }
}

// A bounded disposable exact-record editor.
@MainActor @Observable
final class SavedContactEditPresentation {
    private var generation = UUID()
    private var scope: PersonalPresentation.Scope?
    private var reference: SavedContactReference?
    private var originatingTab: AppTab?
    private(set) var original: SavedPrivateContactResult?
    var details = SavedContactDetails()
    var photoChange: SavedContactPhotoChange = .unchanged
    private(set) var busy = false
    private(set) var failed = false
    private(set) var requiresReload = false
    private(set) var deleted = false

    func clear() {
        generation = UUID(); scope = nil; reference = nil; originatingTab = nil; original = nil
        details = .init(); photoChange = .unchanged
        busy = false; failed = false; requiresReload = false; deleted = false
    }
    private func current(_ state: AppState, attempt: UUID) -> Bool {
        generation == attempt && !Task.isCancelled && scope == state.personalPresentationScope &&
            state.privateContacts.canRead && state.selectedTab == originatingTab && reference?.owner == state.currentMemberIdentity
    }
    var canSave: Bool {
        original != nil && !busy && !requiresReload &&
            details.photo == original?.contact.details.photo &&
            (details != original?.contact.details.withEditingLabelDefaults || photoChange != .unchanged) && (try? details.validate()) != nil
    }
    // Seed the exact owner/record/revision before the editor's first body.
    // A current GET is still required before any conditional write.
    func seed(_ reference: SavedContactReference, state: AppState, originatingTab: AppTab = .contacts) {
        guard reference.owner == state.currentMemberIdentity, state.privateContacts.canRead,
              state.selectedTab == originatingTab else { return }
        clear()
        self.reference = reference; scope = state.personalPresentationScope; self.originatingTab = originatingTab
        if let value = state.privateContacts.cachedSavedPrivateContact(reference) {
            original = value; details = value.contact.details.withEditingLabelDefaults
        }
        requiresReload = true
    }
    enum ReadResult { case loaded, failed, unavailable, obsolete }
    @discardableResult
    func load(_ reference: SavedContactReference, state: AppState, originatingTab: AppTab = .contacts) async -> ReadResult {
        guard reference.owner == state.currentMemberIdentity, state.privateContacts.canRead,
              state.selectedTab == originatingTab else { clear(); return .obsolete }
        if self.reference != reference || scope != state.personalPresentationScope || self.originatingTab != originatingTab {
            seed(reference, state: state, originatingTab: originatingTab)
        }
        generation = UUID()
        let attempt = generation, openingDetails = details, openingPhoto = photoChange
        busy = true; failed = false; requiresReload = true
        defer { if generation == attempt { busy = false } }
        do {
            let value = try await state.privateContacts.savedPrivateContact(reference)
            guard current(state, attempt: attempt) else { return .obsolete }
            original = value
            if details == openingDetails && photoChange == openingPhoto {
                details = value.contact.details.withEditingLabelDefaults; photoChange = .unchanged
            }
            requiresReload = false
            return .loaded
        } catch {
            guard current(state, attempt: attempt) else { return .obsolete }
            if let error = error as? BasstokAPIError, [401, 403, 404, 421].contains(error.status) {
                clear()
                return .unavailable
            }
            failed = true; requiresReload = true
            return .failed
        }
    }
    enum Change { case save, delete }
    func change(_ change: Change, state: AppState) async -> Bool {
        let attempt = generation
        guard current(state, attempt: attempt), let original, let reference, !busy, !requiresReload else { return false }
        if case .save = change, !canSave { return false }
        let edited = details, photoChange = photoChange
        busy = true; failed = false; requiresReload = true
        defer { if generation == attempt { busy = false } }
        do {
            switch change {
            case .save:
                var result = original
                if edited != original.contact.details {
                    result = try await state.privateContacts.replacePrivateContact(reference, original: original.contact,
                        details: edited, revision: original.revision)
                    guard current(state, attempt: attempt) else { return false }
                    self.original = result
                }
                if photoChange != .unchanged {
                    result = try await state.privateContacts.changePrivateContactPhoto(reference, original: result.contact,
                        change: photoChange, revision: result.revision, available: { self.current(state, attempt: attempt) })
                }
                guard current(state, attempt: attempt) else { return false }
                self.original = result; details = result.contact.details
                self.photoChange = .unchanged; requiresReload = false
            case .delete:
                try await state.privateContacts.deletePrivateContact(reference, revision: original.revision)
                guard current(state, attempt: attempt) else { return false }
                deleted = true
            }
            return true
        } catch {
            guard current(state, attempt: attempt) else { return false }
            // Every uncertain mutation requires a deliberate reload, never blind retry.
            failed = true; requiresReload = true
            return false
        }
    }
}

struct PrivateContactName: Codable, Equatable, Sendable {
    let number: String
    let name: String
    let revision: UInt64

    var isValid: Bool {
        PhoneCall.validNumber(number) && name.utf8.count <= 512 &&
            !name.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }
}

@MainActor @Observable
final class PrivateContactNamePresentation {
    private var generation = UUID()
    private var operation: Task<Void, Never>?
    private(set) var value: PrivateContactName?
    private(set) var selection: ContactNameSelection?
    private(set) var busy = false
    private(set) var failed = false
    private(set) var conflict = false

    func clear() {
        generation = UUID(); operation?.cancel(); operation = nil
        value = nil; selection = nil; busy = false; failed = false; conflict = false
    }

    private func current(_ state: AppState, scope: PersonalPresentation.Scope, attempt: UUID) -> Bool {
        generation == attempt && scope == state.personalPresentationScope &&
            state.privateContacts.canRead && state.selectedTab == .contacts && !Task.isCancelled
    }

    func load(number: String, selection proposed: ContactNameSelection?, hidden: Bool, state: AppState) async {
        clear()
        guard state.privateContacts.canRead, state.selectedTab == .contacts, PhoneCall.validNumber(number) else { return }
        let scope = state.personalPresentationScope, attempt = generation
        busy = true
        let task = Task {
            defer { if generation == attempt { busy = false; operation = nil } }
            do {
                var selected = proposed ?? ContactNameSelection(query: number, hidden: hidden)
                if proposed == nil {
                    var previous: String?
                    while true {
                        let page = try await state.privateContacts.contactDirectory(query: selected.query, cursor: selected.cursor, hidden: hidden)
                        guard current(state, scope: scope, attempt: attempt) else { return }
                        if page.items.contains(where: { $0.target == .phone(number) }) { break }
                        guard let next = page.nextCursor, next != previous else { throw BasstokTransportError.invalidResponse }
                        previous = next; selected.cursor = next
                    }
                }
                let result = try await state.privateContacts.contactName(number: number, selection: selected)
                guard current(state, scope: scope, attempt: attempt) else { return }
                value = result; selection = selected
            } catch {
                guard current(state, scope: scope, attempt: attempt) else { return }
                failed = true
            }
        }
        operation = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func save(name: String, state: AppState) async -> PrivateContactName? {
        guard !busy, let value, let selection, state.privateContacts.canRead, state.selectedTab == .contacts,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.utf8.count <= 512,
              !name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return nil }
        let scope = state.personalPresentationScope, attempt = generation
        busy = true; failed = false; conflict = false
        var saved: PrivateContactName?
        let task = Task {
            defer { if generation == attempt { busy = false; operation = nil } }
            do {
                let result = try await state.privateContacts.saveContactName(name, number: value.number, revision: value.revision, selection: selection)
                guard current(state, scope: scope, attempt: attempt) else { return }
                self.value = result; saved = result
            } catch {
                guard current(state, scope: scope, attempt: attempt) else { return }
                failed = true
                conflict = (error as? BasstokAPIError)?.status == 409
            }
        }
        operation = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        return current(state, scope: scope, attempt: attempt) ? saved : nil
    }
}


@MainActor @Observable
final class PrivateContactsPresentation {
    private struct Context: Equatable {
        let scope: PersonalPresentation.Scope
        let tab: AppTab
        let query: String
        let hidden: Bool
        let sort: ContactDirectorySort
        let list: ContactDirectoryList
        let customList: String?
    }
    private var context: Context?
    private var generation = UUID()
    private var operation: Task<Void, Never>?
    private var reading = false
    private var contacts: [ContactDirectoryEntry] = []
    private var readRevision: UInt64?
    private var selections: [ContactTarget: ContactNameSelection] = [:]
    private(set) var nextCursor: String?
    private(set) var loaded = false
    private(set) var busy = false
    private(set) var failed = false
    private(set) var mutationFailed = false
    private(set) var restartRequired = false
    private(set) var discardedEarlier = false
    static let windowSize = 200

    // Leaving the directory suspends GET work without discarding its bounded
    // presentation or cancelling a separately authorized filing mutation.
    func suspendReads() {
        guard reading else { return }
        generation = UUID(); operation?.cancel(); operation = nil
        reading = false; busy = false
    }
    func clear() {
        generation = UUID(); operation?.cancel(); operation = nil
        context = nil; contacts = []; nextCursor = nil; readRevision = nil
        selections = [:]
        loaded = false; busy = false; reading = false; failed = false; mutationFailed = false; discardedEarlier = false; restartRequired = false
    }
    private func current(_ state: AppState, generation: UUID) -> Bool {
        self.generation == generation && context?.scope == state.personalPresentationScope &&
            state.privateContacts.canRead && state.selectedTab == context?.tab
    }
    func items(in state: AppState) -> [ContactDirectoryEntry] {
        context?.scope == state.personalPresentationScope && state.privateContacts.canRead ? contacts : []
    }
    // Reuse the ordinary directory
    // result to quiet Lists; incomplete/search reads never establish emptiness.
    func confirmsEmptyList(hidden: Bool = false, list: ContactDirectoryList = .all,
                           customList: String? = nil, state: AppState) -> Bool {
        guard let context, context.scope == state.personalPresentationScope,
              state.privateContacts.canRead, readRevision == state.privateContacts.revision,
              loaded, !failed, !restartRequired, !discardedEarlier,
              contacts.isEmpty, nextCursor == nil, context.query.isEmpty,
              context.hidden == hidden else { return false }
        return (context.list == .all && context.customList == nil) ||
            (context.list == list && context.customList == customList)
    }
    func selection(for target: ContactTarget, state: AppState) -> ContactNameSelection? {
        current(state, generation: generation) ? selections[target] : nil
    }
    func saved(_ name: PrivateContactName, state: AppState) {
        guard current(state, generation: generation), let index = contacts.firstIndex(where: { $0.target == .phone(name.number) }) else { return }
        let previous = contacts[index]
        contacts[index] = .init(target: previous.target, name: .init(text: name.name, source: .plain(.override)),
            reasons: [.addressBook] + previous.reasons.filter { $0 != .addressBook }, actions: previous.actions, chat: previous.chat, latest: previous.latest)
        selections = [:]; nextCursor = nil
    }
    func load(state: AppState, query: String = "", hidden: Bool = false, sort: ContactDirectorySort = .recent, list: ContactDirectoryList = .all, customList: String? = nil, more: Bool = false, restarting: Bool = false,
              explicitlyRequested: Bool = true, tab: AppTab = .contacts) async {
        guard !Task.isCancelled, state.privateContacts.canRead, state.selectedTab == tab else { return }
        let requested = Context(scope: state.personalPresentationScope, tab: tab, query: query, hidden: hidden, sort: sort, list: list, customList: customList)
        if requested != context { clear(); context = requested }
        if restarting {
            guard reading || !busy else { return }
            generation = UUID(); operation?.cancel(); operation = nil
            busy = false; selections = [:]; restartRequired = false
        }
        guard !busy, !more || nextCursor != nil else { return }
        let cursor = more && !restartRequired ? nextCursor : nil
        generation = UUID()
        let attempt = generation
        let revision = state.privateContacts.revision
        busy = true; reading = true; failed = false; mutationFailed = false
        let task = Task {
            defer { if generation == attempt { busy = false; reading = false; operation = nil } }
            do {
                let page = try await state.privateContacts.contactDirectory(query: query, cursor: cursor, hidden: hidden, sort: sort, list: list, customList: customList)
                guard !Task.isCancelled, current(state, generation: attempt) else { return }
                guard page.nextCursor == nil || page.nextCursor != cursor else { throw BasstokTransportError.invalidResponse }
                var merged = more ? contacts : []
                var selected = more ? selections : [:]
                for entry in page.items {
                    selected[entry.target] = ContactNameSelection(sort: sort, list: list, customList: customList, query: query, cursor: cursor, hidden: hidden)
                    if let index = merged.firstIndex(where: { $0.target == entry.target }) {
                        merged[index] = try merged[index].merging(entry)
                    } else { merged.append(entry) }
                }
                if !more { discardedEarlier = false }
                if merged.count > Self.windowSize {
                    merged.removeFirst(merged.count - Self.windowSize); discardedEarlier = true
                }
                let targets = Set(merged.map(\.target))
                selections = selected.filter { targets.contains($0.key) }
                contacts = merged; nextCursor = page.nextCursor; loaded = true; restartRequired = false
                readRevision = revision
            } catch {
                guard !Task.isCancelled, current(state, generation: attempt) else { return }
                if let denial = error as? BasstokAPIError, [401, 403, 404, 421].contains(denial.status) {
                    contacts = []; selections = [:]; nextCursor = nil; loaded = false
                }
                restartRequired = (error as? BasstokAPIError)?.status == 409
                if restartRequired { nextCursor = nil; selections = [:] }
                failed = shouldPresentReadRefreshFailure(error, hasSavedData: loaded, explicitlyRequested: explicitlyRequested)
            }
        }
        operation = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    func setHidden(_ hidden: Bool, entry: ContactDirectoryEntry, state: AppState) async -> Bool {
        guard !Task.isCancelled, !busy, current(state, generation: generation), contacts.contains(entry), context?.hidden != hidden else { return false }
        let attempt = generation
        let previous = contacts
        contacts.removeAll { $0.target == entry.target }
        busy = true; mutationFailed = false
        var confirmed = false
        let task = Task {
            defer { if generation == attempt { busy = false; operation = nil } }
            do {
                try await state.privateContacts.setContactHidden(hidden, target: entry.target)
                guard !Task.isCancelled, current(state, generation: attempt) else { return }
                confirmed = true
                selections = [:]; nextCursor = nil
            } catch {
                guard generation == attempt, context?.scope == state.personalPresentationScope,
                      state.privateContacts.canRead else { return }
                contacts = previous
                if Task.isCancelled { return }
                if let denial = error as? BasstokAPIError, [401, 403, 404, 421].contains(denial.status) {
                    contacts = []; nextCursor = nil; loaded = false; failed = true
                }
                mutationFailed = true
            }
        }
        operation = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        return confirmed && current(state, generation: attempt) && !mutationFailed && !contacts.contains(where: { $0.target == entry.target })
    }
}


@MainActor @Observable
final class PrivateContactActivityPresentation {
    private var generation = UUID()
    private var operation: Task<Void, Never>?
    private var scope: PersonalPresentation.Scope?
    private var target: ContactTarget?
    private var originatingTab: AppTab?
    private(set) var items: [ContactActivity] = []
    private(set) var nextCursor: String?
    private(set) var busy = false
    private(set) var loaded = false
    private(set) var failed = false
    private(set) var openFailed = false
    private(set) var restartRequired = false
    private(set) var discardedEarlier = false
    func suspendReads() {
        generation = UUID(); operation?.cancel(); operation = nil; busy = false
    }
    func clear() {
        generation = UUID(); operation?.cancel(); operation = nil; scope = nil; target = nil; originatingTab = nil
        items = []; nextCursor = nil; busy = false; loaded = false; failed = false
        openFailed = false; restartRequired = false; discardedEarlier = false
    }
    func canPresent(target: ContactTarget, state: AppState, originatingTab: AppTab) -> Bool {
        scope == state.personalPresentationScope && self.target == target && self.originatingTab == originatingTab &&
            state.privateContacts.canRead && state.selectedTab == originatingTab
    }
    private func current(_ state: AppState, _ attempt: UUID) -> Bool {
        generation == attempt && scope == state.personalPresentationScope && state.privateContacts.canRead &&
            state.selectedTab == originatingTab && !Task.isCancelled
    }
    func load(target: ContactTarget, state: AppState, originatingTab: AppTab = .contacts, more: Bool = false) async {
        guard !Task.isCancelled else { suspendReads(); return }
        guard state.privateContacts.canRead else { clear(); return }
        guard state.selectedTab == originatingTab else { suspendReads(); return }
        if scope != state.personalPresentationScope || self.target != target || self.originatingTab != originatingTab {
            clear(); scope = state.personalPresentationScope; self.target = target; self.originatingTab = originatingTab
        }
        guard !busy, state.privateContacts.canRead, state.selectedTab == originatingTab, !more || nextCursor != nil else { return }
        let cursor = more && !restartRequired ? nextCursor : nil
        generation = UUID(); let attempt = generation
        busy = true; failed = false; openFailed = false
        let task = Task {
            defer { if generation == attempt { busy = false; operation = nil } }
            do {
                let page = try await state.privateContacts.contactActivity(target: target, cursor: cursor)
                guard current(state, attempt) else { return }
                var merged = more ? items : []
                for item in page.items where !merged.contains(where: { $0.id == item.id }) { merged.append(item) }
                if !more { discardedEarlier = false }
                if merged.count > 200 { merged.removeFirst(merged.count - 200); discardedEarlier = true }
                items = merged; nextCursor = page.nextCursor; loaded = true; restartRequired = false
            } catch {
                guard current(state, attempt) else { return }
                if let denial = error as? BasstokAPIError, [401, 403, 404, 421].contains(denial.status) { items = []; nextCursor = nil; loaded = false }
                restartRequired = (error as? BasstokAPIError)?.status == 409
                if restartRequired { nextCursor = nil }
                failed = true
            }
        }
        operation = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    func resolve(_ item: ContactActivity, target: ContactTarget, state: AppState) async -> ContactActivity? {
        guard item.canOpen, !busy, current(state, generation), self.target == target, items.contains(item) else { return nil }
        let attempt = generation
        busy = true; openFailed = false
        var resolved: ContactActivity?
        let task = Task {
            defer { if generation == attempt { busy = false; operation = nil } }
            do {
                let page = try await state.privateContacts.contactActivity(target: target, source: item.source)
                guard current(state, attempt), let fact = page.items.first, fact.source == item.source else { return }
                resolved = fact
            } catch {
                if current(state, attempt) {
                    openFailed = true
                    if let denial = error as? BasstokAPIError, [401, 403, 404, 421].contains(denial.status) { items = []; nextCursor = nil; loaded = false }
                }
            }
        }
        operation = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        return current(state, attempt) ? resolved : nil
    }
}

